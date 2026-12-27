/**
 * SABR Player - Main player initialization for SABR streaming
 *
 * Re-engineered (from the kira-based POC) to use FreeTube's SABR engine:
 * - Builds a data:application/sabr+json manifest from the youtube.js VideoInfo
 * - Registers FreeTube's sabr: networking scheme (sabr_scheme_plugin.js)
 * - Drives Shaka 5 via the application/sabr+json manifest parser
 *
 * PoToken is minted browser-side via bgutils-js BotGuard (BotGuard/WAA requests
 * are proxied through the Invidious /proxy route for CSP compliance).
 */

'use strict';

var SABRPlayer = (function () {
  var VOLUME_KEY = 'youtube_player_volume';
  // The volume preference (0-1) the remembered volume was saved under
  var VOLUME_PREFERENCE_KEY = 'sabr_player_volume_preference';
  // Same key and format as the classic player (assets/js/player.js), so both players
  // share the saved positions. Only used when the "save player position" preference is on.
  var PLAYBACK_POSITION_KEY = 'save_player_pos';
  var LEGACY_PLAYBACK_POSITION_KEY = 'youtube_playback_positions';
  var MAX_SAVED_POSITIONS = 500;

  // Video codec preference (quality_sabr) -> shaka codec prefixes.
  var CODEC_PREFERENCES = {
    vp9: ['vp09', 'vp9'],
    av1: ['av01'],
    h264: ['avc1']
  };

  var DEFAULT_ABR_CONFIG = {
    enabled: true,
    // Adapt quality to the player element size (like FreeTube), NOT a hard 480p cap.
    // A maxHeight:480 cap made shaka request the 480p format, which then set
    // stickyResolution/lastManualSelectedResolution=480 in the SABR request, so the
    // server LOCKED playback to a blurry 480p even after the cap was lifted.
    restrictToElementSize: true,
    switchInterval: 4,
    useNetworkInformation: false
  };

  // TEMP: bypass the Onesie player-response fetch and use a plain WEB getInfo()
  // instead. The Onesie path yields a ustreamerConfig that does NOT opt us into
  // SABR contexts (server never sends SABR_CONTEXT_UPDATE / context 5), which
  // breaks seeking. A normal WEB getInfo() (like FreeTube's createInnertube)
  // returns the full ustreamerConfig. Onesie to be revisited separately.
  var BYPASS_ONESIE = false;

  // InnerTube client used for the /player request. WebPO tokens minted from a
  // non-youtube.com origin are never attested on the WEB client, and SABR then stops
  // serving media after ~60s. googlevideo's sabr-shaka-example requests the player
  // response with the VISIONOS client instead, which doesn't need an attested token.
  // Overridable for debugging with window.SABR_PLAYER_CLIENT = 'WEB' (Onesie path).
  var PLAYER_CLIENT = 'VISIONOS';
  function playerClient() { return window.SABR_PLAYER_CLIENT || PLAYER_CLIENT; }

  // Longest wait for the InnerTube session (and player script) at startup
  var SESSION_TIMEOUT_MS = 30000;
  // Longest wait for the /player response (request and body)
  var PLAYER_REQUEST_TIMEOUT_MS = 30000;
  // Abort signal applied to the InnerTube requests while `withRequestDeadline` runs
  var requestDeadline = null;

  // State
  var player = null;
  var ui = null;
  var videoElement = null;
  var shakaContainer = null;
  var currentVideoId = '';
  // Video whose media is actually loaded in the element (null while a load is pending),
  // and its duration: playback positions are only ever saved against it.
  var loadedVideoId = null;
  var loadedDuration = 0;
  var savePositionsEnabled = false;
  // Server-side playback position sync (logged-in users with the setting on).
  var savePositionsServerEnabled = false;
  var serverCsrfToken = '';
  var lastServerSavedSecond = -1;
  var hasPlayed = false;         // playback started at least once for the current load
  var loadGeneration = 0;        // bumped by every loadVideo()/dispose(), to drop stale async work
  var isLive = false;
  // An active broadcast (not a post-live DVR replay, which also plays from HLS).
  var isActiveLive = false;
  // Last position reached during playback, for live recovery: a critical error
  // can reset the media element's current time before recovery reads it.
  var lastPlaybackTime = 0;
  // The viewer seeked back to 0 since then: recovery resumes at the start
  var seekedToStart = false;
  var innertube = null;
  var clientConfig = null;
  // Whole second of the last position save (saved like the classic player: on
  // every new second of timeupdate, so seeks while paused are saved too).
  var lastSavedSecond = -1;
  var playbackWebPoToken = null;
  var coldStartToken = null;
  var playbackWebPoTokenContentBinding = null;
  var playbackWebPoTokenCreationLock = false;

  var hlsAudioFormats = [];      // audio formats used to patch live HLS master playlists
  var liveManifest = null;       // { uri, mimeType } of the current live stream, for recovery
  var liveRecoveries = 0;
  // Shaka's TS->MP4 transmuxer intermittently fails on YouTube live HLS segments
  // (error 3018 TRANSMUXING_FAILED, CRITICAL), which leaves the video buffer empty.
  // Reloading the live manifest recovers, so retry a few times.
  var MAX_LIVE_RECOVERIES = 3;
  var sabrStream = null;         // handle returned by setupSabrScheme
  // Guards so per-player-instance listeners/filters are installed once, not once
  // per reload (loadVideo re-runs on every SABR reload).
  var requestFiltersInstalled = false;
  var loadedListenerInstalled = false;
  var keydownInstalled = false;
  var sabrManifest = null;       // captured from player.getManifest() on 'loaded'
  var currentLoadOptions = null; // for onReloadOnce -> re-run loadVideo
  var reloadCount = 0;           // cap reloads to prevent infinite loop on blocked/throttled videos
  // YouTube walls SABR playback at ~60s of content on some videos and only lets a
  // fresh player response (new server_abr_streaming_url) through. FreeTube recovers
  // by reloading the SABR player several times (observed: ~4 reloads before it sticks),
  // so cap high enough to actually recover instead of giving up early — matching
  // FreeTube's behaviour — while still bounding a truly blocked/throttled video.
  var MAX_RELOADS = 10;

  // User-facing strings. The page passes translated ones (setMessages); these are fallbacks.
  var messages = {
    loadFailed: 'Failed to load video with SABR player.',
    unavailable: 'This video is currently unavailable via SABR.',
    throttled: 'YouTube is throttling this request.',
    tryDash: 'Try DASH player instead',
    audioTrack: 'Audio track',
    backoff: 'Throttled by YouTube, retrying in {seconds} s…'
  };
  function setMessages(newMessages) {
    Object.keys(newMessages || {}).forEach(function (key) {
      if (newMessages[key]) messages[key] = newMessages[key];
    });
  }

  // The current page with only the quality switched to the classic DASH player.
  function dashFallbackUrl() {
    var url = new URL(window.location.href);
    url.searchParams.set('quality', 'dash');
    return url.pathname + url.search + url.hash;
  }

  // Show an error over the player, replacing any error already shown there (a
  // reload can fail after the reload limit already showed one).
  function showErrorDisplay(lines) {
    if (!shakaContainer) return;
    shakaContainer.querySelectorAll('.sabr-error-display').forEach(function (el) { el.remove(); });
    shakaContainer.appendChild(createErrorDisplay(lines));
  }

  // Error overlay: one paragraph per line (plain text), then a link to the DASH player.
  function createErrorDisplay(lines) {
    var errorDiv = document.createElement('div');
    errorDiv.className = 'sabr-error-display';
    lines.forEach(function (line) {
      if (!line) return;
      var p = document.createElement('p');
      p.textContent = line;
      errorDiv.appendChild(p);
    });
    // Only offer the DASH player when it can actually play the video (the server
    // redirects DASH requests back to SABR when it has no stream of its own).
    var container = document.getElementById('sabr-player-container');
    if (!container || container.dataset.dashAvailable !== 'false') {
      var linkP = document.createElement('p');
      var link = document.createElement('a');
      link.href = dashFallbackUrl();
      link.textContent = messages.tryDash;
      linkP.appendChild(link);
      errorDiv.appendChild(linkP);
    }
    return errorDiv;
  }

  // The remembered volume, unless the volume preference changed since it was saved
  // (or nothing is remembered yet): then the preference applies.
  function getSavedVolume(preference) {
    var hasPreference = typeof preference === 'number' && isFinite(preference);
    try {
      var v = parseFloat(localStorage.getItem(VOLUME_KEY));
      if (isFinite(v) && (!hasPreference || localStorage.getItem(VOLUME_PREFERENCE_KEY) === String(preference))) {
        return Math.min(Math.max(v, 0), 1);
      }
    } catch (e) {}
    return hasPreference ? preference : 1;
  }
  function saveVolume(volume, preference) {
    try {
      localStorage.setItem(VOLUME_KEY, volume.toString());
      if (typeof preference === 'number' && isFinite(preference)) localStorage.setItem(VOLUME_PREFERENCE_KEY, String(preference));
    } catch (e) {}
  }
  function getPlaybackPositions() {
    try {
      var p = localStorage.getItem(PLAYBACK_POSITION_KEY);
      var positions = p ? JSON.parse(decodeURIComponent(p)) : {};
      return positions && typeof positions === 'object' ? positions : {};
    } catch (e) { return {}; }
  }
  function clearPlaybackPositions() {
    try {
      localStorage.removeItem(PLAYBACK_POSITION_KEY);
      localStorage.removeItem(LEGACY_PLAYBACK_POSITION_KEY);
    } catch (e) {}
  }
  // Persist a position to the server for logged-in users (no-op otherwise). A
  // separate, already-in-flight request is left to finish: lastServerSavedSecond
  // only advances on success, so a dropped save is retried by the next tick.
  var serverSaveInFlight = false;
  function saveCurrentPositionServer(time, force) {
    if (!savePositionsServerEnabled || !serverCsrfToken || !loadedVideoId) return;
    if (serverSaveInFlight) return;
    if (!force && Math.abs(time - lastServerSavedSecond) < 5) return;
    serverSaveInFlight = true;
    var vid = loadedVideoId;
    try {
      var xhr = new XMLHttpRequest();
      xhr.open('POST', '/watch_ajax?action=save_playback_position&redirect=false&id=' + vid + '&time=' + time, true);
      xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
      xhr.onloadend = function () {
        serverSaveInFlight = false;
        if (xhr.status >= 200 && xhr.status < 300) lastServerSavedSecond = time;
      };
      xhr.send('csrf_token=' + encodeURIComponent(serverCsrfToken));
    } catch (e) { serverSaveInFlight = false; }
  }

  // Save the current position of the loaded video (no-op when the preference is off
  // or no load has completed). Like the classic player, the last 15 s aren't saved.
  function saveCurrentPosition(forceServer) {
    if (!savePositionsEnabled || !loadedVideoId || !videoElement || isActiveLive) return;
    var time = Math.floor(videoElement.currentTime);
    if (!isFinite(time)) return;
    // 0 is only saved after a seek back to the start: Shaka also resets the video to
    // 0 when it clears its source (see `recoverLive`)
    if (time < 1 && !seekedToStart) return;
    if (loadedDuration > 0 && time > loadedDuration - 15) return;
    try {
      var positions = getPlaybackPositions();
      if (time < 1) {
        // Like the classic player, a video rewound to the start restarts from it
        delete positions[loadedVideoId];
        localStorage.setItem(PLAYBACK_POSITION_KEY, encodeURIComponent(JSON.stringify(positions)));
        saveCurrentPositionServer(0, true);
        return;
      }
      // Re-insert so the key order is least -> most recently saved, then keep the newest.
      delete positions[loadedVideoId];
      positions[loadedVideoId] = time;
      var ids = Object.keys(positions);
      for (var i = 0; i < ids.length - MAX_SAVED_POSITIONS; i++) delete positions[ids[i]];
      localStorage.setItem(PLAYBACK_POSITION_KEY, encodeURIComponent(JSON.stringify(positions)));
      saveCurrentPositionServer(time, forceServer === true);
    } catch (e) {}
  }
  function getPlaybackPosition(videoId) {
    var time = Number(getPlaybackPositions()[videoId]);
    return isFinite(time) && time > 0 ? time : 0;
  }

  function base64ToU8(base64) {
    // base64ToU8 from googlevideo handles websafe, but for client config we need raw.
    var binary = atob(base64);
    var bytes = new Uint8Array(binary.length);
    for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  }

  async function initInnertube() {
    if (innertube) return innertube;
    try {
      console.info('[SABRPlayer]', 'Initializing InnerTube API');
      if (typeof Innertube === 'undefined') throw new Error('youtubei.js not loaded');

      // Set up Platform.shim.eval for URL deciphering (browser bundle lacks Jinter).
      if (typeof Platform !== 'undefined' && Platform.shim) {
        // youtubei.js >= 18 appends its own `return { n, sig }` to the player script output.
        Platform.shim.eval = async function (data) {
          return new Function(data.output)();
        };
        console.info('[SABRPlayer]', 'Platform.shim.eval configured for URL deciphering');
      } else {
        console.warn('[SABRPlayer]', 'Platform.shim not available, URL deciphering may fail');
      }

      // A stalled session or player script request would leave the player loading
      // forever: abort what's still running (including reading a response body)
      // after SESSION_TIMEOUT_MS. Later InnerTube requests aren't affected.
      var sessionAbort = new AbortController();
      var creating = true;
      var sessionTimer = setTimeout(function () {
        sessionAbort.abort(new Error('Timed out creating the InnerTube session'));
      }, SESSION_TIMEOUT_MS);
      try {
        innertube = await Innertube.create({
          fetch: function (input, init) {
            var signal = creating ? sessionAbort.signal : requestDeadline;
            if (!signal) return SABRHelpers.fetchWithProxy(input, init);
            var own = (init && init.signal) || (input instanceof Request ? input.signal : null);
            if (own && typeof AbortSignal.any === 'function') signal = AbortSignal.any([own, signal]);
            return SABRHelpers.fetchWithProxy(input, Object.assign({}, init, { signal: signal }));
          },
          retrieve_player: true,
          // A locally generated visitorData is rejected on the VISIONOS client
          // ("Sign in to confirm you're not a bot"); fetch a real session instead.
          generate_session_locally: false
        });
      } finally {
        creating = false;
        clearTimeout(sessionTimer);
      }

      // The WEB client (Onesie path) needs BotGuard and the redirector URL; warm both
      // up so they're ready by the time the player response arrives. The default
      // VISIONOS path uses neither, so it doesn't wait for them.
      if (playerClient() === 'WEB') {
        BotguardService.init().catch(function (e) { console.warn('[SABRPlayer]', 'BotGuard init failed', e); });
        if (typeof window.fetchSabrRedirectorUrl === 'function') {
          try {
            await window.fetchSabrRedirectorUrl();
          } catch (e) {
            console.warn('[SABRPlayer]', 'Failed to preload redirector URL', e);
          }
        }
      }

      return innertube;
    } catch (error) {
      console.error('[SABRPlayer]', 'Failed to initialize Innertube', error);
      return null;
    }
  }

  async function fetchOnesieConfig() {
    if (clientConfig && SABRHelpers.isConfigValid(clientConfig)) return clientConfig;
    // Do NOT read a persisted (localStorage) config: its baseUrl embeds the egress IP
    // that YouTube saw at fetch time, so a cached config goes stale when the proxy/egress
    // IP changes and the CDN rejects the mismatched IP. Always refetch fresh.
    try {
      var tvConfigResponse = await SABRHelpers.fetchWithProxy(
        'https://www.youtube.com/tv_config?action_get_config=true&client=lb4&theme=cl',
        {
          method: 'GET',
          headers: { 'User-Agent': 'Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version' }
        }
      );
      var tvConfigText = await tvConfigResponse.text();
      var tvConfigJson = JSON.parse(tvConfigText.slice(4));
      var webPlayerContextConfig = tvConfigJson.webPlayerContextConfig.WEB_PLAYER_CONTEXT_CONFIG_ID_LIVING_ROOM_WATCH;
      var onesieHotConfig = webPlayerContextConfig.onesieHotConfig;

      clientConfig = {
        clientKeyData: base64ToU8(onesieHotConfig.clientKey),
        keyExpiresInSeconds: onesieHotConfig.keyExpiresInSeconds,
        encryptedClientKey: base64ToU8(onesieHotConfig.encryptedClientKey),
        onesieUstreamerConfig: base64ToU8(onesieHotConfig.onesieUstreamerConfig),
        baseUrl: onesieHotConfig.baseUrl,
        timestamp: Date.now()
      };
      // Not persisted to localStorage on purpose (baseUrl embeds a now-stale-on-proxy-change ip).
      return clientConfig;
    } catch (error) {
      console.error('[SABRPlayer]', 'Failed to fetch Onesie client config', error);
      return null;
    }
  }

  // Mint a content-bound (video id) WebPO token in the browser with bgutils-js,
  // like googlevideo's sabr-shaka-example. A cold-start token is kept as a fallback
  // until BotGuard has produced an integrity token.
  async function mintContentWebPO() {
    if (!playbackWebPoTokenContentBinding || playbackWebPoTokenCreationLock) return;
    playbackWebPoTokenCreationLock = true;
    try {
      coldStartToken = BotguardService.mintColdStartToken(playbackWebPoTokenContentBinding);
      // Non-WEB clients (VISIONOS) don't need an attested WebPO token; a cold start token is enough.
      if (playerClient() !== 'WEB') return;
      if (!BotguardService.isInitialized()) await BotguardService.reinit();
      if (BotguardService.isInitialized()) {
        playbackWebPoToken = await BotguardService.mintWebPoToken(decodeURIComponent(playbackWebPoTokenContentBinding));
        console.info('[SABRPlayer]', 'WebPO token created for', playbackWebPoTokenContentBinding);
      } else {
        console.warn('[SABRPlayer]', 'BotGuard not initialized, using cold start token');
      }
    } catch (err) {
      console.error('[SABRPlayer]', 'Error minting WebPO token', err);
    } finally {
      playbackWebPoTokenCreationLock = false;
    }
  }

  // Mint a brand new content-bound WebPO token for the video of the load
  // `generation`. Used by the sabr: scheme when the server answers with
  // StreamProtectionStatus 3 (ATTESTATION_REQUIRED) and refuses to send any more
  // media until we re-attest. See `poTokenMinter`.
  async function mintFreshPoToken(videoId, generation) {
    // A stream of a previous load: its token would be minted for the new video
    if (generation !== loadGeneration) return null;
    // BotGuard only runs on the WEB/Onesie path. Other clients (VISIONOS) don't use
    // an attested token: the scheme handles a null token as a failed renewal.
    if (!videoId || playerClient() !== 'WEB') return null;
    try {
      await BotguardService.reinit();
      if (!BotguardService.isInitialized()) return null;
      var token = await BotguardService.mintWebPoToken(videoId);
      // Another load started meanwhile: the token belongs to a retired request, don't
      // let it replace the new load's token.
      if (generation !== loadGeneration) return null;
      if (token) {
        playbackWebPoToken = token;
        console.info('[SABRPlayer]', 'Re-minted WebPO token after attestation request');
      }
      return token;
    } catch (err) {
      console.warn('[SABRPlayer]', 'Failed to re-mint WebPO token', err);
      return null;
    }
  }

  // Runs `fn` with a deadline on the InnerTube requests it makes: after `ms`, they are
  // aborted, including a response body still being read, and the promise rejects.
  async function withRequestDeadline(ms, message, fn) {
    var controller = new AbortController();
    var timer = setTimeout(function () { controller.abort(new Error(message)); }, ms);
    requestDeadline = controller.signal;
    try {
      return await fn();
    } finally {
      clearTimeout(timer);
      if (requestDeadline === controller.signal) requestDeadline = null;
    }
  }

  // The token renewal function given to the sabr: scheme of the current load
  function poTokenMinter() {
    var videoId = currentVideoId;
    var generation = loadGeneration;
    return function () { return mintFreshPoToken(videoId, generation); };
  }

  // Shaka asks navigator.mediaCapabilities.decodingInfo() about every variant:
  // thousands on a video with many audio tracks. Firefox answers each one slowly
  // (https://bugzilla.mozilla.org/show_bug.cgi?id=2043895), which delayed playback
  // by ~20 s on such videos. The variants only differ by codec, size, frame rate
  // and audio layout, and these answers don't depend on the bitrate: cache them on
  // everything but the bitrate (66 queries instead of 2266 on wCF1HuctBPU).
  // Configurations with DRM aren't cached.
  function installDecodingInfoCache() {
    var capabilities = navigator.mediaCapabilities;
    if (!capabilities || typeof capabilities.decodingInfo !== 'function' || capabilities.decodingInfo.sabrCached) return;
    var decodingInfo = capabilities.decodingInfo.bind(capabilities);
    var cache = new Map();
    var cached = function (config) {
      if (!config || config.keySystemConfiguration) return decodingInfo(config);
      var video = config.video;
      var audio = config.audio;
      var key = JSON.stringify([
        config.type,
        video ? [video.contentType, video.width, video.height, video.framerate, video.hdrMetadataType, video.colorGamut, video.transferFunction] : null,
        audio ? [audio.contentType, audio.channels, audio.samplerate, audio.spatialRendering] : null
      ]);
      var result = cache.get(key);
      if (!result) {
        result = decodingInfo(config);
        cache.set(key, result);
        result.catch(function () { cache.delete(key); });
      }
      // Copy the fields one by one: before Firefox 129, the answer is a
      // MediaCapabilitiesInfo object whose fields are getters on its prototype,
      // which Object.assign() doesn't copy (Shaka then drops every variant).
      return result.then(function (info) {
        return { supported: info.supported, smooth: info.smooth, powerEfficient: info.powerEfficient, configuration: config };
      });
    };
    cached.sabrCached = true;
    capabilities.decodingInfo = cached;
  }

  async function initializeShakaPlayer(containerElement, listenMode, controls, volumePreference) {
    if (!shaka.Player.isBrowserSupported()) {
      throw new Error('Shaka Player is not supported in this browser');
    }
    shaka.polyfill.installAll();
    installDecodingInfoCache();

    shakaContainer = document.createElement('div');
    // Start in the loading state so the spinner is visible during the initial SABR init.
    shakaContainer.className = 'sabr-player-container is-loading';
    shakaContainer.style.width = '100%';
    shakaContainer.style.height = '100%';

    videoElement = document.createElement('video');
    // Playback is started explicitly after load, and only when autoplay is on.
    videoElement.autoplay = false;
    // Like the classic player: iPhone Safari would otherwise switch to its own
    // full-screen player on play, without the Shaka controls
    videoElement.playsInline = true;
    videoElement.setAttribute('playsinline', '');
    videoElement.style.width = '100%';
    videoElement.style.height = '100%';
    videoElement.style.backgroundColor = '#000';

    shakaContainer.appendChild(videoElement);

    // Loading spinner shown during our custom SABR init (Innertube/Onesie/PO token/load)
    // and whenever the video is buffering. Shaka's own spinner only covers its own
    // buffering phase (after player.load), not the pre-load init, so we drive our own.
    var spinnerEl = document.createElement('div');
    spinnerEl.className = 'sabr-loading-spinner';
    shakaContainer.appendChild(spinnerEl);

    containerElement.appendChild(shakaContainer);

    // Caption size: 4.4% of the player's height (like Shaka's 4.4vmin in
    // fullscreen), at least 12px, read by sabr_player.css
    if (typeof ResizeObserver === 'function') {
      // This element, not `shakaContainer`: dispose() resets that variable to null
      // and the observer can still fire for a container being removed
      var captionContainer = shakaContainer;
      new ResizeObserver(function () {
        var size = Math.max(12, Math.round(captionContainer.clientHeight * 0.044));
        captionContainer.style.setProperty('--sabr-caption-size', size + 'px');
      }).observe(captionContainer);
    }

    player = new shaka.Player();
    // Shaka draws the captions itself (and moves them above the controls) only
    // when it knows the video container before player.attach() creates the text
    // displayer: the UI overlay, created after attach(), sets it too late, and the
    // browser's native captions would stay in place when the controls hide.
    if (controls) player.setVideoContainer(shakaContainer);
    player.configure({
      abr: DEFAULT_ABR_CONFIG,
      streaming: {
        // Match FreeTube's SABR streaming config exactly (values YouTube itself uses):
        // large buffering goal, tiny rebuffering goal, big bufferBehind, and a doubled
        // (60s) retry timeout to tolerate the larger SABR UMP responses.
        bufferingGoal: 180,
        rebufferingGoal: 0.02,
        bufferBehind: 300,
        retryParameters: { timeout: 60 * 1000 }
      },
      mediaSource: {
        // Shaka defaults to useSourceElements=true: it then appends a <source type="">
        // child and calls video.load(), which Gecko-family engines (Pale Moon/UXP)
        // reject ("Specified type attribute of "" is not supported") BEFORE the
        // MediaSource opens, so sourceopen never fires and player.attach() hangs
        // forever. Setting the blob URL directly on video.src opens the MSE fine.
        useSourceElements: false
      },
      manifest: {
        // disableVideo is read by our SabrManifestParser to skip video streams for audio-only/listen mode.
        disableVideo: !!listenMode
      }
    });

    videoElement.volume = getSavedVolume(volumePreference);
    videoElement.addEventListener('volumechange', function () { saveVolume(videoElement.volume, volumePreference); });
    videoElement.addEventListener('playing', function () {
      hasPlayed = true;
      player.configure('abr.restrictions.maxHeight', Infinity);
      hideSpinner();
    });
    videoElement.addEventListener('waiting', function () { showSpinner(); });
    videoElement.addEventListener('canplay', function () { hideSpinner(); });
    videoElement.addEventListener('pause', function () { saveCurrentPosition(true); });
    // A finished video restarts from the beginning next time: clear its position.
    videoElement.addEventListener('ended', function () {
      if (!savePositionsEnabled || !loadedVideoId) return;
      try {
        var positions = getPlaybackPositions();
        delete positions[loadedVideoId];
        localStorage.setItem(PLAYBACK_POSITION_KEY, encodeURIComponent(JSON.stringify(positions)));
      } catch (e) {}
      saveCurrentPositionServer(0, true);
    });
    // A seek back to the start, which `timeupdate` alone can't tell apart from the
    // reset of the video when Shaka clears its source (see `recoverLive`)
    videoElement.addEventListener('seeked', function () {
      if (videoElement.currentTime === 0 && hasPlayed) {
        seekedToStart = true;
        // `timeupdate` fired before `seeked`: save the rewind now
        saveCurrentPosition();
      }
    });
    videoElement.addEventListener('timeupdate', enforceEndTime);
    videoElement.addEventListener('timeupdate', function () {
      if (videoElement.currentTime > 0) {
        lastPlaybackTime = videoElement.currentTime;
        seekedToStart = false;
      }
      var second = Math.floor(videoElement.currentTime);
      if (second !== lastSavedSecond) {
        lastSavedSecond = second;
        saveCurrentPosition();
      }
    });

    // Page-level keyboard shortcuts (installed once per SABRPlayer instance).
    // controls=0: no playback shortcuts and no control overlay, like the classic player.
    if (controls && !keydownInstalled) {
      document.addEventListener('keydown', handleKeydown);
      keydownInstalled = true;
    }

    await player.attach(videoElement);

    player.addEventListener('error', function (event) {
      var err = event.detail;
      console.error('[SABRPlayer]', 'Shaka error', err && err.code, err);
      if (!err || err.severity !== shaka.util.Error.Severity.CRITICAL) return;
      if (recoverLive(loadGeneration)) return;
      // The stream stopped and can't be reloaded (not a live stream, or out of
      // reloads). Errors before the load completed are reported by loadVideo().
      if (loadedVideoId !== null) {
        showErrorDisplay([messages.loadFailed, err.message || ('Shaka error ' + err.code)]);
      }
    });

    if (controls && shaka.ui && shaka.ui.Overlay) {
      registerAudioTrackMenu();
      ui = new shaka.ui.Overlay(player, shakaContainer, videoElement);
      ui.configure({
        overflowMenuButtons: overflowMenuButtons(false),
        // Playback shortcuts are owned by handleKeydown (page-wide). Shaka's own would
        // also fire while a control is focused and toggle e.g. mute twice. Shaka still
        // handles its menu/focus navigation (Tab, Escape).
        enableKeyboardPlaybackControls: false,
        // Right-click menu like youtube.com's, with its "Stats for nerds" equivalent:
        // Shaka's statistics panel, limited to what is meaningful for YouTube streams.
        // Mobile keeps Shaka's touch defaults (no custom menu, double tap to seek,
        // fullscreen on rotation).
        customContextMenu: !ui.isMobile(),
        // Mobile: a double tap seeks 10 seconds (Shaka's seekOnTaps), it must not
        // also toggle fullscreen (it would leave fullscreen on every double tap).
        doubleClickForFullscreen: !ui.isMobile(),
        // Shaka's default items (loop, picture in picture, copy/save the video frame)
        // plus the statistics panel.
        contextMenuElements: ['statistics', 'loop', 'picture_in_picture', 'copy_video_frame', 'save_video_frame'],
        statisticsList: [
          'width', 'height', 'currentCodecs', 'streamBandwidth', 'estimatedBandwidth',
          'droppedFrames', 'decodedFrames', 'corruptedFrames', 'bufferingTime',
          'liveLatency', 'loadLatency', 'timeToFirstFrame', 'playTime', 'pauseTime',
          'bytesDownloaded', 'stallsDetected', 'gapsJumped'
        ]
      });
    }
    applyCaptionStyle(getCaptionStyle());

    return player;
  }

  // Reload the live manifest after a critical error (or a failed recovery load), up to
  // MAX_LIVE_RECOVERIES times. `generation` ties the attempt to the load it recovers:
  // it stops once another video load or dispose() replaced it.
  // `resume` is decided once, on the first attempt: a failed reload leaves the video
  // paused (Shaka clears its source), so retries must not read that state again.
  // Returns false when the error is left to the caller (not a live stream, or no
  // reload left).
  function recoverLive(generation, resume, position) {
    if (generation !== loadGeneration || !player) return true;
    if (!isLive || !liveManifest || liveRecoveries >= MAX_LIVE_RECOVERIES) return false;
    liveRecoveries++;
    console.warn('[SABRPlayer]', 'Reloading live stream after a critical error (attempt ' + liveRecoveries + '/' + MAX_LIVE_RECOVERIES + ')');
    // Resume playback after the reload unless the user had paused: the autoplay
    // choice only matters while playback hasn't started yet.
    if (resume === undefined) {
      resume = !!videoElement && (!videoElement.paused || (!hasPlayed && !!(currentLoadOptions && currentLoadOptions.autoplay)));
      // A post-live DVR replay has a fixed timeline: resume where the viewer was. An
      // active broadcast resumes at the live edge (no start position).
      if (!isActiveLive && videoElement) {
        var current = isFinite(videoElement.currentTime) ? videoElement.currentTime : 0;
        if (current > 0) position = current;
        else if (seekedToStart) position = 0;
        else if (lastPlaybackTime > 0) position = lastPlaybackTime;
      }
    }
    player.load(liveManifest.uri, position, liveManifest.mimeType).then(function () {
      if (resume && generation === loadGeneration && videoElement) videoElement.play().catch(function () {});
    }, function (e) {
      // LOAD_INTERRUPTED: another load (or unload) replaced this one; nothing to retry.
      if (e && e.code === shaka.util.Error.Code.LOAD_INTERRUPTED) return;
      console.error('[SABRPlayer]', 'Live stream reload failed', e);
      if (liveRecoveries >= MAX_LIVE_RECOVERIES) {
        if (generation === loadGeneration) showErrorDisplay([messages.loadFailed, e && e.message]);
        return;
      }
      recoverLive(generation, resume, position);
    });
    return true;
  }

  // --- Live HLS master playlist patching (port of FreeTube's patchLiveHlsMainManifest, #9996) ---
  // YouTube's live HLS master playlist doesn't declare the audio streams as EXT-X-MEDIA
  // renditions, so shaka doesn't treat them as one audio track at different qualities
  // (symptom: audio buffers but the video buffer stays empty and playback never starts).
  var MIME_TYPE_CODECS_REGEX = /codecs="?([^"]+)"?/;
  var HLS_AUDIO_PARAMS_ITAG_REGEX = /\/sgoap\/[^/]*?itag%3D(\d+)/;
  // eslint-disable-next-line no-control-regex
  var HLS_QUOTED_STRING_REGEX = /[\0-\u001F"\u007F-\u009F]/g;
  var ITAG_139_SAMPLE_RATE = '22050';

  function cleanHlsString(text) {
    return text.trim().replace(HLS_QUOTED_STRING_REGEX, '');
  }

  function getAudioTrackName(format) {
    if (format.audio_track && format.audio_track.display_name) return format.audio_track.display_name;
    if (format.language) {
      try {
        var name = new Intl.DisplayNames('en-US', { type: 'language', languageDisplay: 'standard', fallback: 'none' }).of(format.language);
        if (name !== undefined) return name;
      } catch (e) {}
    }
    return 'Untitled';
  }

  function patchLiveHlsMainManifest(data, audioFormats) {
    // HLS allows CRLF line endings; drop the CR so attributes appended below stay on the tag line.
    var lines = new TextDecoder().decode(data).trim().split(/\r?\n/);
    var linesToInsert = [];
    var firstStreamIndex = -1;

    for (var i = 0; i < lines.length; i++) {
      if (lines[i].indexOf('#EXT-X-STREAM-INF:') !== 0) continue;
      if (firstStreamIndex === -1) firstStreamIndex = i;

      var itagMatch = (lines[i + 1] || '').match(HLS_AUDIO_PARAMS_ITAG_REGEX);
      if (itagMatch !== null) {
        var itag = parseInt(itagMatch[1], 10);
        var format = audioFormats.find(function (f) { return f.itag === itag; });
        // itag 139 is in the HLS manifest but usually not in the API response; it matches
        // itag 140 except for half the sample rate.
        if (!format && itag === 139) format = audioFormats.find(function (f) { return f.itag === 140; });

        // Leave a rendition whose audio metadata is incomplete as it is.
        if (format && (!isFinite(format.audio_channels) || (itag !== 139 && !isFinite(format.audio_sample_rate)) ||
            !MIME_TYPE_CODECS_REGEX.test(format.mime_type || ''))) {
          format = null;
        }
        // A variant that already has an audio group is left as it is
        if (format && /[:,]AUDIO=/.test(lines[i])) format = null;
        if (format) {
          var sampleRate = itag === 139 && format.itag !== 139 ? ITAG_139_SAMPLE_RATE : format.audio_sample_rate.toFixed(0);
          var codec = format.mime_type.match(MIME_TYPE_CODECS_REGEX)[1];
          var groupId = codec.split('.', 1)[0] + '-' + format.audio_channels + '-' + (sampleRate || 0);
          var mediaLine = '#EXT-X-MEDIA:TYPE=AUDIO,' +
            'GROUP-ID="' + groupId + '",' +
            'NAME="' + cleanHlsString(getAudioTrackName(format)) + '",' +
            'LANGUAGE="' + (format.language ? cleanHlsString(format.language) : 'und') + '",' +
            'DEFAULT=' + (format.is_original ? 'YES' : 'NO') + ',' +
            'AUTOSELECT=' + (format.is_auto_dubbed ? 'NO' : 'YES') + ',' +
            // Quoted strings, as RFC 8216 requires for CHANNELS and AUDIO
            'CHANNELS="' + format.audio_channels.toFixed(0) + '",' +
            'SAMPLE-RATE=' + sampleRate;

          lines[i] = lines[i] + ',AUDIO="' + groupId + '"';
          if (linesToInsert.indexOf(mediaLine) === -1) linesToInsert.push(mediaLine);
        }
      }
      // the next line is the URL line
      i++;
    }

    if (linesToInsert.length === 0) return data;
    Array.prototype.splice.apply(lines, [firstStreamIndex, 0].concat(linesToInsert));
    // EXT-X-MEDIA with CHANNELS needs version 7; keep a single EXT-X-VERSION tag.
    var versionIndex = lines.findIndex(function (line) { return line.indexOf('#EXT-X-VERSION:') === 0; });
    if (versionIndex === -1) {
      lines.splice(1, 0, '#EXT-X-VERSION:7');
    } else if (!(parseInt(lines[versionIndex].slice('#EXT-X-VERSION:'.length), 10) >= 7)) {
      lines[versionIndex] = '#EXT-X-VERSION:7';
    }
    return new TextEncoder().encode(lines.join('\n') + '\n');
  }

  // YouTube's HLS audio-only segments ("goap" URLs) are raw AAC with an ID3
  // timestamp, but their URLs end in "/file/seg.ts". Shaka picks its MPEG-TS
  // converter from that extension and fails on them (error 3018), which made
  // live streams and post-live replays reload every few seconds. googlevideo
  // ignores that file name, so name them "seg.aac": Shaka then uses its AAC
  // converter. Video segments ("govp") are real MPEG-TS and stay as they are.
  var HLS_AUDIO_SEGMENT_REGEX = /^(.*\/goap\/.*\/file\/seg)\.ts$/gm;

  function patchHlsAudioSegmentNames(data) {
    var text = new TextDecoder().decode(data);
    if (text.indexOf('#EXTM3U') === -1 || text.indexOf('/goap/') === -1) return data;
    return new TextEncoder().encode(text.replace(HLS_AUDIO_SEGMENT_REGEX, '$1.aac'));
  }

  // YouTube's live streams carry no audio language metadata (only the same audio at two
  // bitrates), so the language menu would just list "Undetermined" twice. Hide it for lives.
  function overflowMenuButtons(live) {
    var buttons = ['captions', 'quality', 'sabr_audio_tracks', 'playback_rate', 'loop', 'picture_in_picture'];
    return live ? buttons.filter(function (b) { return b !== 'sabr_audio_tracks'; }) : buttons;
  }

  function codecFamily(mimeType) {
    var codecs = (/codecs="?([^",;]+)/.exec(mimeType || '') || [])[1] || '';
    return Object.keys(CODEC_PREFERENCES).find(function (family) {
      return CODEC_PREFERENCES[family].some(function (prefix) { return codecs.indexOf(prefix) === 0; });
    }) || null;
  }

  function canDecode(fmt) {
    // decodingInfo rejects the short "vp9" YouTube uses: give the full form, like
    // Shaka does
    var mimeType = (fmt.mime_type || '').replace(/codecs="vp9"/, 'codecs="vp09.00.10.08"');
    if (navigator.mediaCapabilities && navigator.mediaCapabilities.decodingInfo) {
      return navigator.mediaCapabilities.decodingInfo({
        type: 'media-source',
        video: {
          contentType: mimeType,
          width: fmt.width,
          height: fmt.height,
          bitrate: fmt.bitrate || 1,
          framerate: fmt.fps || 30
        }
      }).then(function (info) { return !!info.supported; }, function () { return false; });
    }
    return Promise.resolve(!!(window.MediaSource && MediaSource.isTypeSupported(mimeType)));
  }

  function hasByteRange(range) {
    return !!range && isFinite(range.start) && isFinite(range.end) && range.end >= range.start;
  }

  // Shaka plays a single video codec family, so the preferred codec hides the
  // qualities only other codecs have (u7MTwS99Tq8: VP9 stops at 360p, H.264 goes
  // to 1080p). Like youtube.com, use a codec that covers the best quality this
  // browser can decode (capped by the quality preference): the preferred one when
  // it does, otherwise the first that does, in CODEC_PREFERENCES order.
  async function chooseCodecFamily(adaptiveFormats, preferred, qualityPreference) {
    var cap = parseInt(qualityPreference, 10);
    var capped = isFinite(cap);
    // Per family: the highest decodable height (at or below the cap when one is set),
    // and the lowest decodable one
    var maxHeight = {};
    var minHeight = {};
    await Promise.all(adaptiveFormats.map(function (fmt) {
      var family = fmt.height ? codecFamily(fmt.mime_type) : null;
      // Same rule as sabr_manifest_parser.js: a format without init/index ranges
      // isn't in the manifest, so it must not decide the codec family
      if (!family || !hasByteRange(fmt.init_range) || !hasByteRange(fmt.index_range)) return null;
      return canDecode(fmt).then(function (ok) {
        if (!ok) return;
        minHeight[family] = Math.min(minHeight[family] || Infinity, fmt.height);
        if (capped && fmt.height > cap) return;
        maxHeight[family] = Math.max(maxHeight[family] || 0, fmt.height);
      });
    }));

    // Nothing decodable: let Shaka decide
    if (Object.keys(minHeight).length === 0) return preferred;
    var families = Object.keys(maxHeight);
    // "worst", or nothing under the cap: the lowest quality is used, take the family
    // that goes the lowest (the preferred one on a tie)
    if (qualityPreference === 'worst' || families.length === 0) {
      var lowest = Math.min.apply(null, Object.keys(minHeight).map(function (f) { return minHeight[f]; }));
      if (minHeight[preferred] === lowest) return preferred;
      var lowestFamily = Object.keys(CODEC_PREFERENCES).find(function (f) { return minHeight[f] === lowest; });
      console.info('[SABRPlayer]', 'Using ' + lowestFamily + ' instead of ' + preferred + ': it goes down to ' + lowest + 'p');
      return lowestFamily;
    }
    var target = Math.max.apply(null, families.map(function (f) { return maxHeight[f]; }));

    if ((maxHeight[preferred] || 0) >= target) return preferred;
    var fallback = Object.keys(CODEC_PREFERENCES).find(function (f) { return (maxHeight[f] || 0) >= target; });
    console.info('[SABRPlayer]', 'Using ' + fallback + ' instead of ' + preferred + ': ' + preferred +
      ' only goes up to ' + (maxHeight[preferred] || 0) + 'p, ' + fallback + ' to ' + maxHeight[fallback] + 'p' +
      (capped ? ' (at most ' + cap + 'p)' : ''));
    return fallback;
  }

  // Video quality preference (quality_sabr_resolution), with the same rules as the
  // classic DASH player: "auto" keeps ABR; "best"/"worst" pin the highest/lowest
  // quality; a height pins the highest quality at or below it (the lowest one when
  // none is). The audio track in use is kept. Choosing "Auto" in the player's
  // quality menu turns ABR back on.
  function applyQualityPreference(quality) {
    if (!player || !quality || quality === 'auto') return;
    var all = player.getVariantTracks();
    var active = all.find(function (t) { return t.active; });
    if (!active) return;
    var tracks = all.filter(function (t) {
      return t.height && t.originalAudioId === active.originalAudioId;
    }).sort(function (a, b) { return (a.height - b.height) || (a.bandwidth - b.bandwidth); });
    if (tracks.length === 0) return;

    var target;
    if (quality === 'best') {
      target = tracks[tracks.length - 1];
    } else if (quality === 'worst') {
      target = tracks[0];
    } else {
      var maxHeight = parseInt(quality, 10);
      if (!isFinite(maxHeight)) return;
      var fitting = tracks.filter(function (t) { return t.height <= maxHeight; });
      target = fitting.length ? fitting[fitting.length - 1] : tracks[0];
    }

    player.configure('abr.enabled', false);
    player.selectVariantTrack(target, /* clearBuffer= */ true);
  }

  // Preferred captions (the captions preference, or `subtitles` in the link): like the
  // classic player, show the first track whose name or language matches, in order.
  function applyCaptionPreference(preferred) {
    if (!player || !preferred || preferred.length === 0) return;
    var tracks = player.getTextTracks();
    for (var i = 0; i < preferred.length; i++) {
      var wanted = preferred[i].toLowerCase();
      // Name or full language tag first (pt-BR), then the base language (pt)
      var track = tracks.find(function (t) {
        return (t.label || '').toLowerCase() === wanted || (t.language || '').toLowerCase() === wanted;
      }) || tracks.find(function (t) {
        return (t.language || '').toLowerCase().split('-')[0] === wanted;
      });
      if (track) {
        // Shaka 5 shows a selected text track (there is no separate visibility toggle)
        player.selectTextTrack(track);
        return;
      }
    }
  }

  // Audio track menu (port of FreeTube's AudioTrackSelection). Shaka's own language
  // menu lists one entry per language + codec, and ignores labels: a video with
  // original and "Stable Volume" (DRC) audio showed "French AAC" twice and "French
  // Opus" twice. Here tracks are deduplicated by label, language, channel count and
  // spatial audio (the codec is left to ABR), and shown by their label.
  function deduplicateAudioTracks(tracks) {
    var known = new Map();
    tracks.forEach(function (track) {
      var id = track.label + '_' + track.language + '_' + track.channelsCount + '_' + track.spatialAudio;
      if (!known.has(id) || track.active) known.set(id, track);
    });
    return Array.from(known.values());
  }

  function audioTrackName(track) {
    if (track.label) return track.label;
    try {
      return new Intl.DisplayNames([document.documentElement.lang || 'en', 'en'], { type: 'language' }).of(track.language);
    } catch (e) {
      return track.language;
    }
  }

  var audioTrackMenuRegistered = false;
  function registerAudioTrackMenu() {
    if (audioTrackMenuRegistered || !shaka.ui || !shaka.ui.SettingsMenu || !shaka.ui.OverflowMenu) return;
    audioTrackMenuRegistered = true;
    var icons = shaka.ui.Enums.MaterialDesignSVGIcons;

    class AudioTrackSelection extends shaka.ui.SettingsMenu {
      constructor(parent, controls) {
        super(parent, controls, icons.LANGUAGE);
        this.button.classList.add('shaka-language-button', 'shaka-tooltip-status');
        this.menu.classList.add('shaka-audio-languages');

        var checkmark = new shaka.ui.Icon(null, icons.CHECKMARK).getSvgElement();
        checkmark.classList.add('shaka-chosen-item');
        checkmark.setAttribute('aria-hidden', 'true');
        this.checkmark_ = checkmark;

        this.backButton.ariaLabel = this.localization.resolve('BACK');
        this.button.ariaLabel = messages.audioTrack;
        this.nameSpan.textContent = messages.audioTrack;
        this.backSpan.textContent = messages.audioTrack;

        var update = this.updateAudioTracks_.bind(this);
        ['loading', 'trackschanged', 'variantchanged', 'adaptation'].forEach(function (name) {
          this.eventManager.listen(this.player, name, update);
        }, this);
        this.updateAudioTracks_();
      }

      checkAvailability() {
        this.updateAudioTracks_();
      }

      updateAudioTracks_() {
        var menu = this.menu;
        var tracks = deduplicateAudioTracks(this.player.getAudioTracks());
        // Quality changes (adaptation) fire often: only rebuild when the audio choices
        // changed, so a keyboard user browsing the menu doesn't lose focus.
        var signature = tracks.map(function (t) { return audioTrackName(t) + (t.active ? '*' : ''); }).join('|');
        if (signature === this.signature_ && menu.childElementCount > 0) {
          this.button.classList.toggle('shaka-hidden', tracks.length < 2 || this.isSubMenuOpened);
          return;
        }
        this.signature_ = signature;
        var hadFocus = menu.contains(document.activeElement);

        var backButton = menu.querySelector('.shaka-back-to-overflow-button');
        while (menu.firstChild) menu.removeChild(menu.firstChild);
        if (backButton) menu.appendChild(backButton);

        tracks.forEach(function (track) {
          var button = document.createElement('button');
          button.setAttribute('role', 'menuitemradio');
          button.addEventListener('click', this.onAudioTrackSelected_.bind(this, track));
          var span = document.createElement('span');
          span.textContent = audioTrackName(track);
          button.appendChild(span);
          if (track.active) {
            button.appendChild(this.checkmark_);
            span.classList.add('shaka-chosen-item');
            button.setAttribute('aria-checked', 'true');
            this.currentSelection.textContent = span.textContent;
          } else {
            button.setAttribute('aria-checked', 'false');
          }
          menu.appendChild(button);
        }, this);

        // Like Shaka's own menus, move the focus back to the chosen item after a rebuild
        if (hadFocus) {
          var chosen = menu.querySelector('[aria-checked="true"]') || backButton;
          if (chosen) chosen.focus();
        }

        this.button.setAttribute('shaka-status', this.currentSelection.textContent);
        // Only worth a menu when there is an actual choice
        this.button.classList.toggle('shaka-hidden', tracks.length < 2 || this.isSubMenuOpened);
      }

      onAudioTrackSelected_(track) {
        // Let ABR pick the codec for this track
        this.player.selectAudioTrack(Object.assign({}, track, { codecs: null }));
        var config = { preferSpatialAudio: !!track.spatialAudio };
        if (track.language && track.language !== 'und') config.preferredAudioLanguage = track.language;
        if (track.label) config.preferredAudioLabel = track.label;
        if (track.channelsCount) config.preferredAudioChannelCount = track.channelsCount;
        this.player.configure(config);
      }
    }

    shaka.ui.OverflowMenu.registerElement('sabr_audio_tracks', {
      create: function (rootElement, controls) { return new AudioTrackSelection(rootElement, controls); }
    });
  }

  // YouTube's WebVTT captions (fmt=vtt) carry cue settings like "align:start
  // position:0%", which Shaka honors: the captions stick to the left of the video.
  // The classic player gets its captions from /api/v1/captions, without cue
  // settings, so they are centered: drop the settings to show them the same way.
  var VTT_CUE_TIMING_REGEX = /^(\s*(?:\d+:)?\d{2}:\d{2}\.\d{3}\s+-->\s+(?:\d+:)?\d{2}:\d{2}\.\d{3})[^\r\n]*/gm;

  function isYouTubeCaptionResponse(response) {
    try {
      return new URL(response.uri).pathname.endsWith('/api/timedtext');
    } catch (e) {
      return false;
    }
  }

  function centerCaptionCues(data) {
    var text = new TextDecoder().decode(data);
    if (text.replace(/^\uFEFF/, '').indexOf('WEBVTT') !== 0) return data;
    return new TextEncoder().encode(text.replace(VTT_CUE_TIMING_REGEX, '$1'));
  }

  // Route non-sabr: requests (captions, storyboards, image tiles) through the
  // Invidious /proxy so they satisfy CSP. The sabr: scheme is handled
  // separately by setupSabrScheme and also routes through /proxy internally.
  function setupRequestFilters() {
    var networkingEngine = player && player.getNetworkingEngine ? player.getNetworkingEngine() : null;
    if (!networkingEngine) return;

    networkingEngine.registerRequestFilter(function (type, request) {
      var uri = request.uris[0];
      if (!uri) return;
      // sabr: is owned by the SABR scheme plugin; never rewrite it here.
      if (uri.indexOf('sabr:') === 0) return;
      try {
        var url = new URL(uri);
      } catch (e) { return; }

      if (!SABRHelpers.isGoogleVideoURL(url)) return;

      // Reuse the shared proxy helper so __host/__headers are set consistently.
      var proxied = SABRHelpers.proxyUrl(url, request.headers || {});
      proxied.searchParams.set('alr', 'yes');
      request.uris[0] = proxied.toString();
    });

    networkingEngine.registerResponseFilter(function (type, response, context) {
      if (isYouTubeCaptionResponse(response)) {
        response.data = centerCaptionCues(response.data);
        return;
      }
      if (
        hlsAudioFormats.length > 0 &&
        type === shaka.net.NetworkingEngine.RequestType.MANIFEST &&
        context && context.type === shaka.net.NetworkingEngine.AdvancedRequestType.MASTER_PLAYLIST
      ) {
        response.data = patchLiveHlsMainManifest(response.data, hlsAudioFormats);
      }
      if (
        type === shaka.net.NetworkingEngine.RequestType.MANIFEST &&
        context && context.type === shaka.net.NetworkingEngine.AdvancedRequestType.MEDIA_PLAYLIST
      ) {
        response.data = patchHlsAudioSegmentNames(response.data);
      }
    });
  }

  // Map a youtube.js Format to the SabrManifest "formats" entry shape expected
  // by sabr_manifest_parser.js (port of FreeTube's SabrManifestParser).
  function mapFormatToManifestEntry(fmt) {
    var audioTrack = fmt.audio_track || null;
    var colorInfo = fmt.color_info || null;
    return {
      itag: fmt.itag,
      lastModified: fmt.last_modified_ms,
      mimeType: fmt.mime_type,
      xtags: fmt.xtags,
      bitrate: fmt.bitrate,
      initRange: fmt.init_range,
      indexRange: fmt.index_range,
      width: fmt.width,
      height: fmt.height,
      frameRate: fmt.fps,
      quality: fmt.quality,
      language: fmt.language,
      audioSampleRate: fmt.audio_sample_rate,
      audioChannels: fmt.audio_channels,
      isDrc: fmt.is_drc,
      isVoiceBoost: fmt.is_vb,
      isOriginal: fmt.is_original,
      isDubbed: fmt.is_dubbed,
      isAutoDubbed: fmt.is_auto_dubbed,
      isDescriptive: fmt.is_descriptive,
      isSecondary: fmt.is_secondary,
      spatialAudio: !!(fmt.spatial_audio_type),
      label: audioTrack ? audioTrack.display_name : undefined,
      colorTransferCharacteristics: colorInfo ? colorInfo.transfer_characteristics : undefined,
      colorPrimaries: colorInfo ? colorInfo.primaries : undefined
    };
  }

  function buildCaptions(videoInfo) {
    var out = [];
    var tracks = videoInfo.captions && videoInfo.captions.caption_tracks;
    if (!tracks) return out;
    for (var i = 0; i < tracks.length; i++) {
      var c = tracks[i];
      var url;
      try {
        url = new URL(c.base_url);
        url.searchParams.set('fmt', 'vtt');
        url = url.toString();
      } catch (e) {
        url = c.base_url;
      }
      out.push({
        id: c.vss_id,
        url: url,
        label: c.name ? c.name.text : (c.language_code || ''),
        language: c.language_code || 'und',
        mimeType: 'text/vtt'
      });
    }
    return out;
  }

  // Rewrite a storyboard template URL to a same-origin URL so the seek-bar thumbnail tiles
  // load under CSP img-src 'self'. Reuses Invidious's EXISTING storyboard proxy route (the
  // one the classic video.js player uses), matching src/invidious/videos/storyboard.cr:
  //   https://<authority>.ytimg.com/sb/<rest>  ->  /sb/<authority>/<rest>
  // A raw string swap (not URL parsing) preserves the '$M' tile placeholder and the literal
  // '$' inside the signature (sigh=rs$AOn...).
  function proxyStoryboardUrl(templateUrl) {
    var m = templateUrl.match(/^https?:\/\/(i\d?)\.ytimg\.com\/sb\/(.*)$/);
    if (m) {
      return '/sb/' + m[1] + '/' + m[2];
    }
    // Fallback for non-ytimg hosts: generic SABR /proxy (same-origin for CSP).
    try {
      var u = new URL(templateUrl);
      return '/proxy' + u.pathname +
        (u.search ? u.search + '&' : '?') +
        '__host=' + encodeURIComponent(u.host) + '&__headers=%5B%5D';
    } catch (e) {
      return templateUrl;
    }
  }

  function buildStoryboards(videoInfo) {
    var out = [];
    var sb = videoInfo.storyboards;
    if (!sb || sb.type !== 'PlayerStoryboardSpec') return out;
    var boards = sb.boards || [];
    // Pick the highest-res storyboard (matches FreeTube behaviour).
    var board = boards.length ? boards[boards.length - 1] : null;
    if (!board) return out;
    out.push({
      templateUrl: proxyStoryboardUrl(board.template_url),
      mimeType: 'image/webp',
      columns: board.columns,
      rows: board.rows,
      thumbnailCount: board.thumbnail_count,
      thumbnailWidth: board.thumbnail_width,
      thumbnailHeight: board.thumbnail_height,
      storyboardCount: board.storyboard_count,
      interval: board.interval > 0 ? board.interval / 1000 : 0
    });
    return out;
  }

  // Build a data:application/sabr+json manifest URI from a youtube.js VideoInfo.
  // Port of FreeTube's Watch.js#createLocalSabrManifest.
  function buildSabrManifest(videoInfo, poToken, clientInfo) {
    var streamingData = videoInfo.streaming_data;
    if (!streamingData || !streamingData.server_abr_streaming_url || !streamingData.adaptive_formats) {
      return null;
    }

    var url = new URL(streamingData.server_abr_streaming_url);
    url.searchParams.set('alr', 'yes');
    if (videoInfo.cpn) url.searchParams.set('cpn', videoInfo.cpn);

    var sabrData = {
      url: url.toString(),
      poToken: poToken || '',
      ustreamerConfig: videoInfo.player_config &&
        videoInfo.player_config.media_common_config &&
        videoInfo.player_config.media_common_config.media_ustreamer_request_config &&
        videoInfo.player_config.media_common_config.media_ustreamer_request_config.video_playback_ustreamer_config || '',
      clientInfo: clientInfo
    };
    SABRPlayer._lastSabrData = sabrData;

    var adaptiveFormats = streamingData.adaptive_formats;
    var duration = Infinity;
    for (var i = 0; i < adaptiveFormats.length; i++) {
      var d = adaptiveFormats[i].approx_duration_ms;
      if (typeof d === 'number' && d < duration) duration = d;
    }
    if (!isFinite(duration)) duration = (videoInfo.basic_info && videoInfo.basic_info.duration) ? videoInfo.basic_info.duration * 1000 : 0;
    duration = duration / 1000;

    var formats = [];
    for (var j = 0; j < adaptiveFormats.length; j++) {
      formats.push(mapFormatToManifestEntry(adaptiveFormats[j]));
    }

    var sabrManifest = {
      duration: duration,
      formats: formats,
      captions: buildCaptions(videoInfo),
      storyboards: buildStoryboards(videoInfo),
      // youtubei.js's VideoInfo doesn't expose chapters (yet): none are sent
      chapters: []
    };

    return 'data:' + window.MANIFEST_TYPE_SABR + ',' + encodeURIComponent(JSON.stringify(sabrManifest));
  }

  function getPlayerWidth() { return videoElement ? videoElement.clientWidth : 1280; }
  function getPlayerHeight() { return videoElement ? videoElement.clientHeight : 720; }
  function getPlayer() { return player; }
  function getManifest() { return sabrManifest; }

  // Loading spinner: toggled via an 'is-loading' class on the player container.
  function showSpinner() { if (shakaContainer) shakaContainer.classList.add('is-loading'); }
  function hideSpinner() { if (shakaContainer) shakaContainer.classList.remove('is-loading'); }

  // Global keyboard shortcuts (YouTube-style). Shaka's built-in shortcuts only fire when a
  // control is focused, so we add a page-level handler. Ignored while typing in a field.
  // --- Shortcuts shared with the classic player (player.js) ---

  var PLAYBACK_RATES = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];
  // Caption style, changed with = / - (size), w (background) and o (text opacity),
  // and kept per browser like video.js's text track settings.
  var CAPTION_STYLE_KEY = 'sabr_caption_style';
  var CAPTION_SCALES = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4];
  var CAPTION_BACKGROUND_OPACITIES = [0, 0.5, 1];
  var CAPTION_TEXT_OPACITIES = [0.5, 1];

  function getCaptionStyle() {
    try { return JSON.parse(localStorage.getItem(CAPTION_STYLE_KEY)) || {}; } catch (e) { return {}; }
  }

  function applyCaptionStyle(style) {
    if (!player) return;
    var config = {};
    if (isFinite(style.fontScaleFactor)) config.fontScaleFactor = style.fontScaleFactor;
    if (isFinite(style.backgroundOpacity)) {
      config.backgroundColor = 'black';
      config.backgroundOpacity = style.backgroundOpacity;
    }
    if (isFinite(style.fontOpacity)) config.fontOpacity = style.fontOpacity;
    player.configure({ textDisplayer: config });
  }

  function changeCaptionStyle(key, values, defaultValue, step, wrap) {
    var style = getCaptionStyle();
    var index = values.indexOf(isFinite(style[key]) ? style[key] : defaultValue);
    if (index === -1) index = values.indexOf(defaultValue);
    index = wrap ? (index + step + values.length) % values.length : Math.min(values.length - 1, Math.max(0, index + step));
    style[key] = values[index];
    try { localStorage.setItem(CAPTION_STYLE_KEY, JSON.stringify(style)); } catch (e) {}
    applyCaptionStyle(style);
  }

  // c: hide the shown captions, or show the last hidden (or the first) track.
  var lastTextTrackId = null;
  function toggleCaptions() {
    var tracks = player.getTextTracks();
    var active = tracks.find(function (t) { return t.active; });
    if (active) {
      lastTextTrackId = active.id;
      player.selectTextTrack(null);
      return;
    }
    var track = tracks.find(function (t) { return t.id === lastTextTrackId; }) || tracks[0];
    if (track) player.selectTextTrack(track);
  }

  function changePlaybackRate(steps) {
    var current = player.getPlaybackRate();
    var index = PLAYBACK_RATES.indexOf(current);
    if (index === -1) {
      // Not a listed rate: start from the closest one
      index = PLAYBACK_RATES.reduce(function (best, rate, i) {
        return Math.abs(rate - current) < Math.abs(PLAYBACK_RATES[best] - current) ? i : best;
      }, 0);
    }
    var rate = PLAYBACK_RATES[Math.min(PLAYBACK_RATES.length - 1, Math.max(0, index + steps))];
    if (rate !== current) player.trickPlay(rate);
  }

  // , and . : pause and step one frame, at the video's frame rate when known.
  function stepFrame(direction) {
    videoElement.pause();
    var variant = player.getVariantTracks().find(function (t) { return t.active; });
    var fps = (variant && variant.frameRate) || 29.97;
    var duration = isFinite(videoElement.duration) ? videoElement.duration : Infinity;
    videoElement.currentTime = Math.min(duration, Math.max(0, videoElement.currentTime + direction / fps));
  }

  function handleKeydown(e) {
    if (!player || !videoElement) return;
    if (e.ctrlKey || e.altKey || e.metaKey) return;
    var t = e.target;
    var tag = (t && t.tagName) || '';
    if (/^(INPUT|TEXTAREA|SELECT)$/.test(tag) || (t && t.isContentEditable)) return;
    // Let a focused button (e.g. a Shaka control or menu item) handle its own activation.
    if (tag === 'BUTTON' && (e.key === ' ' || e.key === 'Enter')) return;
    var dur = isFinite(videoElement.duration) ? videoElement.duration : Infinity;
    var handled = true;
    switch (e.key) {
      case ' ':
      case 'k':
        if (videoElement.paused) videoElement.play().catch(function () {}); else videoElement.pause();
        break;
      case 'ArrowLeft':
        videoElement.currentTime = Math.max(0, videoElement.currentTime - 5);
        break;
      case 'ArrowRight':
        videoElement.currentTime = Math.min(dur, videoElement.currentTime + 5);
        break;
      case 'j':
        videoElement.currentTime = Math.max(0, videoElement.currentTime - 10);
        break;
      case 'l':
        videoElement.currentTime = Math.min(dur, videoElement.currentTime + 10);
        break;
      case 'ArrowUp':
        videoElement.volume = Math.min(1, videoElement.volume + 0.05);
        break;
      case 'ArrowDown':
        videoElement.volume = Math.max(0, videoElement.volume - 0.05);
        break;
      case 'm':
        videoElement.muted = !videoElement.muted;
        break;
      case 'f':
        if (document.fullscreenElement) { document.exitFullscreen(); }
        else if (shakaContainer && shakaContainer.requestFullscreen) { shakaContainer.requestFullscreen(); }
        break;
      case 'c':
        toggleCaptions();
        break;
      case 'N':
      case 'MediaTrackNext':
        // next_video() is defined by watch.js (the next video of the page)
        if (typeof window.next_video === 'function') window.next_video();
        else handled = false;
        break;
      case ',':
        stepFrame(-1);
        break;
      case '.':
        stepFrame(1);
        break;
      case '>':
        changePlaybackRate(1);
        break;
      case '<':
        changePlaybackRate(-1);
        break;
      case '=':
        changeCaptionStyle('fontScaleFactor', CAPTION_SCALES, 1, 1, false);
        break;
      case '-':
        changeCaptionStyle('fontScaleFactor', CAPTION_SCALES, 1, -1, false);
        break;
      case 'w':
        changeCaptionStyle('backgroundOpacity', CAPTION_BACKGROUND_OPACITIES, 0, 1, true);
        break;
      case 'o':
        changeCaptionStyle('fontOpacity', CAPTION_TEXT_OPACITIES, 1, 1, true);
        break;
      // Media keys
      case 'MediaPlayPause':
        if (videoElement.paused) videoElement.play().catch(function () {}); else videoElement.pause();
        break;
      case 'MediaPlay':
        videoElement.play().catch(function () {});
        break;
      case 'MediaPause':
        videoElement.pause();
        break;
      case 'MediaStop':
        videoElement.pause();
        videoElement.currentTime = 0;
        break;
      case 'MediaFastForward':
        videoElement.currentTime = Math.min(dur, videoElement.currentTime + 5);
        break;
      case 'MediaRewind':
      case 'MediaTrackPrevious':
        videoElement.currentTime = Math.max(0, videoElement.currentTime - 5);
        break;
      default:
        // number keys 0-9 -> seek to that fraction of the video
        if (e.key >= '0' && e.key <= '9' && isFinite(dur)) {
          videoElement.currentTime = dur * (parseInt(e.key, 10) / 10);
        } else {
          handled = false;
        }
    }
    if (handled) e.preventDefault();
  }

  function wireSabrStream(loadFn) {
    if (!sabrStream) return;
    // A reload request (or backoff notice) from a stream that a newer load replaced
    // must not act on the new video.
    var wiredGeneration = loadGeneration;
    sabrStream.onBackoffRequested(function (info) {
      // A stream that a newer load replaced: its throttling isn't the new video's
      if (wiredGeneration !== loadGeneration) return;
      var ms = info && info.backoffMs ? info.backoffMs : 0;
      console.warn('[SABRPlayer] SABR backoff requested:', ms, 'ms');
      var toast = document.querySelector('.sabr-backoff-toast');
      if (!toast && shakaContainer) {
        toast = document.createElement('div');
        toast.className = 'sabr-backoff-toast';
        toast.style.cssText = 'position:absolute;bottom:48px;left:50%;transform:translateX(-50%);background:rgba(0,0,0,0.75);color:#fff;padding:6px 12px;border-radius:4px;font-size:13px;pointer-events:none;z-index:10';
        shakaContainer.appendChild(toast);
      }
      if (toast) {
        toast.textContent = messages.backoff.replace('{seconds}', (ms / 1000).toFixed(1));
        clearTimeout(toast._t);
        toast._t = setTimeout(function () { if (toast.parentNode) toast.parentNode.removeChild(toast); }, Math.max(ms + 500, 2000));
      }
    });
    sabrStream.onReloadOnce(function () {
      if (wiredGeneration !== loadGeneration) return;
      reloadCount++;
      if (reloadCount >= MAX_RELOADS) {
        console.error('[SABRPlayer] SABR reload limit reached; giving up on video', currentVideoId);
        showErrorDisplay([messages.unavailable, messages.throttled]);
        return;
      }
      console.warn('[SABRPlayer] SABR reload requested by server; re-loading video (attempt ' + reloadCount + '/' + MAX_RELOADS + ')');
      // Match FreeTube's reloadView(): re-fetch with a FRESH innertube session
      // (new visitorData) and a re-attested BotGuard, instead of reusing the same
      // session identity. The 60s SABR wall is tied to the session/streaming
      // context, so a fresh session is what actually lets the reload recover.
      // Once playback started, resume where the viewer is, even at 0 after a seek
      // there (the element can read 0 when Shaka cleared it: use the last position)
      var resumeAt;
      if (hasPlayed && videoElement) {
        var current = isFinite(videoElement.currentTime) ? videoElement.currentTime : 0;
        if (current > 0) resumeAt = current;
        else if (seekedToStart) resumeAt = 0;
        else if (lastPlaybackTime > 0) resumeAt = lastPlaybackTime;
      }
      var wasPaused = !!(videoElement && videoElement.paused);
      innertube = null;
      clientConfig = null;
      playbackWebPoToken = null;
      coldStartToken = null;
      try { BotguardService.dispose(); } catch (e) {}
      var reloadOptions = Object.assign({}, currentLoadOptions || {});
      // The excerpt's own start (start=...) stays the loop start
      if (reloadOptions.loopStart === undefined) reloadOptions.loopStart = reloadOptions.startTime;
      if (resumeAt !== undefined) reloadOptions.startTime = resumeAt;
      // A server-requested reload resumes at the same position, in the same play/pause
      // state, loop and speed (the user may have changed them since the page loaded).
      // Before playback has started, the video is paused because nothing called play()
      // yet: keep the requested autoplay instead of treating it as a user pause.
      if (hasPlayed) {
        reloadOptions.startPaused = wasPaused;
        reloadOptions.autoplay = !wasPaused;
      }
      // Before the load completed, the player hasn't applied the requested settings
      // yet (quality, audio track, loop, speed): keep the copied options then.
      var loaded = loadedVideoId !== null;
      // Keep the quality mode the viewer may have changed in the menu: Auto, or the
      // resolution picked (the closest one at or below it if it's gone)
      if (loaded && player && !(currentLoadOptions && currentLoadOptions.listen)) {
        var activeTrack = player.getVariantTracks().find(function (t) { return t.active; });
        if (player.getConfiguration().abr.enabled) reloadOptions.qualityPreference = 'auto';
        else if (activeTrack && activeTrack.height) reloadOptions.qualityPreference = String(activeTrack.height);
      }
      // ...and the audio track (e.g. a dub chosen in the audio menu)
      var activeAudio = loaded && player && player.getVariantTracks().find(function (t) { return t.active; });
      if (activeAudio) {
        reloadOptions.audioSelection = {
          videoId: currentVideoId,
          language: activeAudio.language || '',
          role: (activeAudio.audioRoles && activeAudio.audioRoles[0]) || '',
          label: activeAudio.label || '',
          channelCount: activeAudio.channelsCount || 0
        };
      }
      if (loaded && videoElement) {
        // The volume and captions the viewer may have changed since the load,
        // instead of the ones the page asked for (volume=, subtitles=)
        reloadOptions.volume = videoElement.volume;
        var activeText = player && player.getTextTracks().find(function (t) { return t.active; });
        reloadOptions.preferredCaptions = activeText ? [activeText.label || activeText.language] : [];
        reloadOptions.loop = videoElement.loop;
        // Shaka sets the element's rate to 0 while buffering: read the rate it
        // restores afterwards, and keep the previous speed if it has none
        var rate = player && typeof player.getPlaybackRate === 'function' ? player.getPlaybackRate() : videoElement.playbackRate;
        if (rate > 0) reloadOptions.speed = rate;
      }
      if (currentVideoId && loadFn) {
        loadFn(currentVideoId, shakaContainer, reloadOptions).catch(function (e) {
          // LOAD_INTERRUPTED (7001): another load (or an unload) replaced this one.
          // That isn't a failure, the newer load reports its own outcome.
          if (e && e.code === shaka.util.Error.Code.LOAD_INTERRUPTED) return;
          console.error('[SABRPlayer]', 'SABR reload failed', e);
          showErrorDisplay([messages.loadFailed, e && e.message]);
        });
      }
    });
  }

  // streamerContext.clientInfo for the SABR requests, built from the innertube session
  // context (WEB), like FreeTube's local.js and googlevideo's sabr-shaka-example, which
  // also send WEB info with a VISIONOS player response. Do NOT switch this to the
  // VISIONOS client info: tested with ws46W52Xo4A, the server then answers the very
  // first SABR requests with RELOAD_PLAYER_RESPONSE on every reload and playback
  // never starts, while WEB info plays past 60 s and seeks fine.
  function buildClientInfo() {
    var ctxClient = innertube.session && innertube.session.context && innertube.session.context.client;
    var clientName = ctxClient ? ctxClient.clientName : 'WEB';
    return {
      clientName: parseInt(Constants.CLIENT_NAME_IDS[clientName], 10) || 1,
      clientVersion: ctxClient ? ctxClient.clientVersion : Constants.CLIENTS.WEB.VERSION,
      osName: ctxClient ? ctxClient.osName : undefined,
      osVersion: ctxClient ? ctxClient.osVersion : undefined
    };
  }

  // Apply the page's playback settings (speed, loop) to the media element.
  // The `end` parameter: at the end time, pause, or go back to the start of the
  // excerpt when looping (like the classic player's end marker).
  var endTimeReached = false;
  function enforceEndTime() {
    var endTime = currentLoadOptions && currentLoadOptions.endTime;
    if (!endTime || !videoElement || loadedVideoId === null) return;
    if (videoElement.currentTime < endTime) { endTimeReached = false; return; }
    if (endTimeReached) return;
    endTimeReached = true;
    if (videoElement.loop) {
      var loopStart = currentLoadOptions.loopStart !== undefined ? currentLoadOptions.loopStart : currentLoadOptions.startTime;
      videoElement.currentTime = loopStart || 0;
    } else {
      videoElement.pause();
    }
  }

  function applyPlaybackSettings(options) {
    if (typeof options.volume === 'number' && isFinite(options.volume)) videoElement.volume = options.volume;
    var speed = Number(options.speed);
    // Shaka drives the media element's rate (0 while buffering), so go through it.
    if (isFinite(speed) && speed > 0 && speed !== player.getPlaybackRate()) {
      player.trickPlay(speed);
    }
    videoElement.loop = !!options.loop;
  }

  /**
   * Load a video.
   * @param {string} videoId
   * @param {HTMLElement} containerElement
   * @param {Object} [options]
   * @param {boolean} [options.autoplay] - start playback once loaded
   * @param {boolean} [options.loop]
   * @param {boolean} [options.listen] - audio only
   * @param {number} [options.speed] - playback rate
   * @param {number} [options.startTime] - explicit start position (seconds)
   * @param {boolean} [options.savePlayerPos] - save/restore the playback position
   * @param {string} [options.codecPreference] - 'vp9' | 'av1' | 'h264'
   * @param {string} [options.qualityPreference] - 'auto' | 'best' | 'worst' | '1080p', ...
   */
  async function loadVideo(videoId, containerElement, options) {
    options = options || {};
    var generation = ++loadGeneration;
    hasPlayed = false;
    // Positions are only saved against media that finished loading: record the
    // current one, then stop saving until this load completes.
    saveCurrentPosition();
    loadedVideoId = null;
    lastSavedSecond = -1;
    savePositionsEnabled = options.savePlayerPos === true;
    if (!savePositionsEnabled) clearPlaybackPositions();
    savePositionsServerEnabled = options.savePlayerPosServer === true;
    serverCsrfToken = options.csrfToken || '';
    lastServerSavedSecond = -1;

    if (videoId !== currentVideoId) { reloadCount = 0; liveRecoveries = 0; }
    // The previous live manifest belongs to the previous load: no recovery of it
    // while this one loads.
    liveManifest = null;
    lastPlaybackTime = 0;
    seekedToStart = false;
    currentVideoId = videoId;
    currentLoadOptions = options;
    playbackWebPoToken = null;
    playbackWebPoTokenContentBinding = videoId;
    showSpinner(); // re-show on reloads (container already exists)

    try {
      // Start Shaka player init (DOM + polyfills) in parallel with network init.
      var shakaPromise;
      if (!player) {
        requestFiltersInstalled = false;
        loadedListenerInstalled = false;
        shakaPromise = initializeShakaPlayer(containerElement, options.listen, options.controls !== false, options.volumePreference);
      } else {
        player.configure('abr', DEFAULT_ABR_CONFIG);
        player.configure('manifest.disableVideo', !!options.listen);
        shakaPromise = Promise.resolve();
      }

      // Network init chain: Innertube -> (WEB only) Onesie config -> PoToken.
      var netPromise = (async function () {
        if (!innertube) {
          var session = await initInnertube();
          if (!session) throw new Error('Failed to initialize Innertube');
          // A newer load took over meanwhile: it uses its own session, don't replace it
          if (generation !== loadGeneration) throw new Error('Load superseded');
          innertube = session;
        }
        // The Onesie client config is only used by the WEB/Onesie path.
        // fetchOnesieConfig() reuses a cached config until it expires.
        if (playerClient() === 'WEB') {
          await fetchOnesieConfig();
        }
        // Mint a content-bound PoToken before getInfo so streaming_data includes
        // the server_abr_streaming_url and so the SABR requests authenticate.
        try { await mintContentWebPO(); } catch (e) { console.warn('[SABRPlayer] poToken mint failed, continuing', e); }
      })();

      await Promise.all([shakaPromise, netPromise]);
      var poToken = playbackWebPoToken || coldStartToken || '';
      if (!requestFiltersInstalled) {
        setupRequestFilters();
        requestFiltersInstalled = true;
      }

      // Default: plain /player request with the VISIONOS client. Debug path
      // (window.SABR_PLAYER_CLIENT = 'WEB'): fetch it through Onesie so the SABR
      // streaming URL isn't bound to the proxy's egress IP, falling back to getInfo().
      // Media flows over SABR (sabr_scheme_plugin.js) either way.
      var videoInfo;
      var cpn = SABRHelpers.generateRandomString(16);
      if (playerClient() !== 'WEB') {
        // Bounded: a stalled connection (e.g. between the browser and the instance)
        // would otherwise leave the player loading forever
        var directResponse = await withRequestDeadline(PLAYER_REQUEST_TIMEOUT_MS, 'Timed out fetching the player response', function () {
          return innertube.actions.execute('/player', {
            videoId: videoId,
            contentCheckOk: true,
            racyCheckOk: true,
            client: playerClient(),
            playbackContext: {
              contentPlaybackContext: {
                signatureTimestamp: innertube.session.player && innertube.session.player.signature_timestamp
              }
            }
          });
        });
        videoInfo = new window.YT.VideoInfo([directResponse], innertube.actions, cpn);
        console.info('[SABRPlayer]', 'Player response fetched with the ' + playerClient() + ' client');
      } else try {
        if (BYPASS_ONESIE) {
          throw new Error('Onesie bypassed (BYPASS_ONESIE) - using plain WEB getInfo');
        }
        if (typeof window.fetchOnesiePlayerResponse !== 'function' || !window.YT || !window.YT.VideoInfo) {
          throw new Error('Onesie support not loaded');
        }
        var playerResponse = await window.fetchOnesiePlayerResponse(innertube, videoId, poToken || undefined, clientConfig);
        videoInfo = new window.YT.VideoInfo(
          [{ success: true, status_code: 200, data: playerResponse }],
          innertube.actions,
          cpn
        );
        console.info('[SABRPlayer]', 'Player response fetched via Onesie (WEB)');
      } catch (onesieErr) {
        console.warn('[SABRPlayer]', 'Onesie player request failed, falling back to getInfo:', onesieErr);
        videoInfo = await innertube.getInfo(videoId, { po_token: poToken || undefined });
      }
      if (!videoInfo || !videoInfo.playability_status || videoInfo.playability_status.status !== 'OK') {
        var reason = (videoInfo && videoInfo.playability_status && videoInfo.playability_status.reason) || 'Unknown error';
        throw new Error('Video unavailable: ' + reason);
      }
      // A newer load took over while this one waited for the player response: it
      // must not touch the shared state (the catch below reports it as superseded).
      if (generation !== loadGeneration) throw new Error('Load superseded');
      var basicInfo = videoInfo.basic_info || {};
      // Live and post-live DVR streams use YouTube's HLS/DASH manifest instead of SABR
      // (like FreeTube). Only an active broadcast starts at the live edge; a post-live
      // DVR replay keeps the requested start position.
      isLive = !!(basicInfo.is_live || basicInfo.is_post_live_dvr);
      var startAtLiveEdge = !!basicInfo.is_live;
      // disable_proxy: livestreams. The SABR player plays lives through /proxy, so
      // like the classic player, it doesn't play them on such an instance.
      if (isLive && options.livestreamsDisabled) {
        throw new Error('Livestreams are disabled on this instance.');
      }
      isActiveLive = startAtLiveEdge;

      var streamingData = videoInfo.streaming_data;
      if (!streamingData) throw new Error('No streaming data available');

      var clientInfo = buildClientInfo();

      var manifestUri;
      var manifestMimeType;
      hlsAudioFormats = [];
      if (isLive) {
        // Live: don't route through the SABR parser yet; use HLS/DASH.
        manifestUri = streamingData.hls_manifest_url || streamingData.dash_manifest_url;
        manifestMimeType = streamingData.hls_manifest_url ? 'application/x-mpegurl' : 'application/dash+xml';
        if (streamingData.hls_manifest_url) {
          hlsAudioFormats = (streamingData.adaptive_formats || []).filter(function (f) {
            return f.mime_type && f.mime_type.indexOf('audio/mp4') === 0;
          });
          if (innertube.session && innertube.session.player && innertube.session.player.decipher) {
            try { streamingData.hls_manifest_url = await innertube.session.player.decipher(streamingData.hls_manifest_url); } catch (e) {}
          }
          manifestUri = streamingData.hls_manifest_url;
        }
      } else {
        if (streamingData.server_abr_streaming_url && innertube.session && innertube.session.player && innertube.session.player.decipher) {
          try {
            streamingData.server_abr_streaming_url = await innertube.session.player.decipher(streamingData.server_abr_streaming_url);
          } catch (e) {
            console.warn('[SABRPlayer] Failed to decipher server_abr_streaming_url', e);
          }
        }

        manifestUri = buildSabrManifest(videoInfo, poToken, clientInfo);
        if (!manifestUri) {
          // No SABR URL available - fall back to DASH.
          var dashManifest = await videoInfo.toDash({ manifest_options: { captions_format: 'vtt', include_thumbnails: false } });
          // btoa() only takes Latin-1: encode the XML (labels like 日本語) as UTF-8 first
          var manifestBytes = new TextEncoder().encode(dashManifest);
          var manifestBinary = '';
          for (var b = 0; b < manifestBytes.length; b += 0x8000) {
            manifestBinary += String.fromCharCode.apply(null, manifestBytes.subarray(b, b + 0x8000));
          }
          manifestUri = 'data:application/dash+xml;base64,' + btoa(manifestBinary);
        }
      }

      if (!manifestUri) throw new Error('Could not find a valid manifest URI');
      // Check ownership again after the async steps above, before publishing the scheme,
      // the manifest and the player configuration.
      if (generation !== loadGeneration) throw new Error('Load superseded');

      // Capture the parsed manifest once Shaka has loaded it, so the sabr:
      // scheme plugin can read variant/segment indices from it. Install once per
      // player instance (loadVideo re-runs on every reload).
      if (!loadedListenerInstalled) {
        player.addEventListener('loaded', function () {
          if (typeof player.getManifest === 'function') {
            sabrManifest = player.getManifest();
          }
        });
        loadedListenerInstalled = true;
      }

      // Default to the ORIGINAL audio track: its language (not a dub) and the 'main'
      // role (not the DRC "Stable Volume" or voice boost variants). Without this, shaka
      // picks the first variant or the highest bitrate one; it doesn't honor our
      // `primary`/original flag on its own. Each preference falls back to the next.
      if (!isLive && streamingData.adaptive_formats) {
        var originalAudioLang = '';
        for (var afi = 0; afi < streamingData.adaptive_formats.length; afi++) {
          var af = streamingData.adaptive_formats[afi];
          if (af.is_original && af.language) { originalAudioLang = af.language; break; }
        }
        var audioPreference = function (role) {
          return { language: originalAudioLang, role: role, label: '', channelCount: 0, codec: '' };
        };
        var audioPreferences = [audioPreference('main'), audioPreference('')];
        // A server-requested reload keeps the track the viewer was listening to
        // (see wireSabrStream), falling back to the original one if it's gone
        var selection = options.audioSelection;
        if (selection && selection.videoId === videoId) {
          audioPreferences.unshift({ language: selection.language, role: selection.role, label: selection.label, channelCount: selection.channelCount, codec: '' });
        }
        try { player.configure('preferredAudio', audioPreferences); } catch (e) {}
      }

      // Preferred video codec (quality_sabr preference). Shaka keeps a single codec
      // family; it falls back to another one when the preferred codec isn't available
      // or can't be decoded.
      var codecPreference = options.codecPreference;
      if (!isLive && !options.listen && streamingData.adaptive_formats) {
        codecPreference = await chooseCodecFamily(streamingData.adaptive_formats, codecPreference, options.qualityPreference);
        if (generation !== loadGeneration) throw new Error('Load superseded');
      }
      var preferredCodecs = CODEC_PREFERENCES[codecPreference] || [];
      player.configure('preferredVideo', preferredCodecs.map(function (codec) {
        return { label: '', role: '', language: '', codec: codec, hdrLevel: '', layout: '' };
      }));

      var duration = Number(basicInfo.duration) || 0;
      var startTime = options.startTime;
      if (startTime === undefined && savePositionsEnabled) {
        // Prefer the server-stored position (shared across devices) over the local one.
        var savedTime = (options.watchedPosition != null) ? options.watchedPosition : getPlaybackPosition(videoId);
        // Like the classic player: a video watched (nearly) to the end starts over.
        startTime = (duration > 0 && savedTime >= duration - 20) ? 0 : savedTime;
      }

      // Without MediaSource, Shaka plays HLS with the browser's own player, giving it
      // the YouTube URL: the request filter that routes requests through this
      // instance doesn't apply there, so the browser would contact YouTube itself.
      // Same check as Shaka's (device/abstract_device.js supportsMediaSource).
      var mediaSourceClass = window.ManagedMediaSource || window.MediaSource;
      if (isLive && (!mediaSourceClass || typeof mediaSourceClass.isTypeSupported !== 'function')) {
        throw new Error('This browser can only play live streams by loading them directly from YouTube.');
      }
      // Register the sabr: scheme only now, right before loading: Shaka looks the
      // scheme up on each request, so until then the stream still playing (on a
      // server-requested reload) keeps its own handler and session.
      if (!isLive && window.setupSabrScheme && SABRPlayer._lastSabrData) {
        if (sabrStream) {
          try { sabrStream.cleanup(); } catch (e) {}
        }
        sabrStream = window.setupSabrScheme(
          SABRPlayer._lastSabrData, getPlayer, getManifest, getPlayerWidth, getPlayerHeight, poTokenMinter()
        );
        wireSabrStream(loadVideo);
      }
      liveManifest = isLive ? { uri: manifestUri, mimeType: manifestMimeType } : null;
      if (ui) ui.configure({ overflowMenuButtons: overflowMenuButtons(isLive) });
      var mimeType = isLive
        ? manifestMimeType
        : (manifestUri.indexOf('data:' + window.MANIFEST_TYPE_SABR) === 0 ? window.MANIFEST_TYPE_SABR : undefined);
      await player.load(manifestUri, startAtLiveEdge ? undefined : startTime, mimeType);

      if (generation !== loadGeneration) {
        // Another loadVideo() or dispose() took over while this one was loading.
        return { player: player, videoElement: videoElement, videoInfo: videoInfo };
      }

      applyPlaybackSettings(options);
      // Audio only: show the video thumbnail instead of a black box, like the
      // classic player
      if (options.listen && options.poster) videoElement.poster = options.poster;
      else videoElement.removeAttribute('poster');
      if (!options.listen) {
        applyQualityPreference(options.qualityPreference);
        applyCaptionPreference(options.preferredCaptions);
      }
      loadedVideoId = videoId;
      loadedDuration = isActiveLive ? 0 : duration;

      // Autoplay only when asked to; a server-requested reload that happened while the
      // user had the video paused stays paused (options.startPaused).
      if (options.autoplay && !options.startPaused) {
        videoElement.play().catch(function (err) {
          if (err.name === 'NotAllowedError') console.warn('[SABRPlayer]', 'Autoplay was prevented by the browser');
        });
      }


      return { player: player, videoElement: videoElement, videoInfo: videoInfo };
    } catch (error) {
      if (generation !== loadGeneration) {
        // Superseded (e.g. a server-requested reload interrupted this load): the
        // newer load owns the player now, so this one is not a failure.
        console.info('[SABRPlayer]', 'Load superseded by a newer one');
        return { player: player, videoElement: videoElement, videoInfo: null, superseded: true };
      }
      console.error('[SABRPlayer]', 'Error loading video:', error);
      hideSpinner();
      throw error;
    }
  }

  async function dispose() {
    loadGeneration++;
    hasPlayed = false;
    saveCurrentPosition();
    loadedVideoId = null;
    if (keydownInstalled) { document.removeEventListener('keydown', handleKeydown); keydownInstalled = false; }

    if (sabrStream) { try { sabrStream.cleanup(); } catch (e) {} sabrStream = null; }
    // The UI overlay owns the player: destroy it first (it destroys the player too),
    // and only destroy the player directly when there is no overlay.
    if (ui) {
      await ui.destroy();
      ui = null;
    } else if (player) {
      await player.destroy();
    }
    player = null;
    if (shakaContainer && shakaContainer.parentNode) shakaContainer.parentNode.removeChild(shakaContainer);

    videoElement = null;
    shakaContainer = null;
    currentVideoId = '';
    sabrManifest = null;
  }

  function getPlayerInstance() { return player; }
  function getVideoElement() { return videoElement; }

  return {
    loadVideo: loadVideo,
    dispose: dispose,
    getPlayer: getPlayerInstance,
    getVideoElement: getVideoElement,
    setMessages: setMessages,
    createErrorDisplay: createErrorDisplay,
    initInnertube: initInnertube,
    fetchOnesieConfig: fetchOnesieConfig
  };
})();

window.SABRPlayer = SABRPlayer;
