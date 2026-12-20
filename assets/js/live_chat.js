'use strict';

(function () {
    // Start at poll() for transport, render() for a batch, createRow() for a post.
    var MAX_ROWS = 150;
    var MAX_TRIMMED_IDS = 10000;

    var chat = document.getElementById('live-chat');
    if (!chat) return;

    var log = document.getElementById('live-chat-log');
    var status = chat.querySelector('[role="status"]');
    var retry = chat.querySelector('button');
    var filter = document.getElementById('live-chat-mode');
    var mode, pendingMode;
    var pin, banner;
    var messages = new Map();
    var deleted = new Set();
    var trimmed = new Set();
    var nextPoll = 0;
    var pollInterval = 5000;
    var retryDelay = 2000;
    var wasAvailable = false;
    var continuation, timer, request;
    var ended = false;
    var retrying = false;
    var following = true;
    var reading;

    function nearBottom() {
        return log.scrollHeight - log.clientHeight - log.scrollTop < 8;
    }

    // A long post can scroll independently while the log is still at the bottom.
    log.addEventListener('scroll', function (event) {
        if (!chat.open || !log.clientHeight) return;
        var row = event.target;
        if (row === log) {
            if (!nearBottom()) reading = null;
        } else if (row.parentNode === log) {
            reading = row.scrollHeight - row.clientHeight - row.scrollTop > 1 ? row : null;
        }
        following = !reading && nearBottom();
    }, true);
    if (typeof ResizeObserver !== 'undefined') {
        var resize = new ResizeObserver(function () {
            if (chat.open && following) log.scrollTop = log.scrollHeight;
        });
        resize.observe(log);
    }

    // Message content, images and the pinned banner.
    function eventLabel(kind) {
        if (kind === 'paid') return status.dataset.paid || 'Super Chat';
        if (kind === 'sticker') return status.dataset.sticker || 'Super Sticker';
        if (kind === 'membership') return status.dataset.membership || 'Membership';
        return '';
    }

    function appendPart(text, part, sticker) {
        // Use only Invidious image proxy paths and keep the text available offline.
        if (!part.image || !/^\/ggpht\/(?:ytc\/)?[A-Za-z0-9_=-]+$/.test(part.image)) {
            text.appendChild(document.createTextNode(part.text));
            return;
        }
        var fallback = document.createElement('span');
        fallback.textContent = part.text;
        fallback.className = 'chat-alt';
        fallback.setAttribute('aria-hidden', 'true');
        var image = document.createElement('img');
        image.alt = part.text;
        image.className = sticker ? 'chat-sticker' : 'chat-emoji';
        image.loading = 'lazy';
        image.onerror = function () {
            // The fallback can wrap onto multiple lines. Preserve the user's
            // follow state before the row changes height.
            var pinned = following && !reading && chat.open && log.contains(image);
            image.remove();
            fallback.className = '';
            fallback.removeAttribute('aria-hidden');
            if (pinned) log.scrollTop = log.scrollHeight;
        };
        image.src = part.image;
        text.appendChild(image);
        text.appendChild(fallback);
    }

    function updatePin(changes, cleared) {
        var previous = pin;
        if (!continuation || (pin && cleared && cleared.has(pin.message.authorId))) pin = null;
        (changes || []).forEach(function (change) {
            if (change.message) pin = change;
            else if (pin && pin.actionId === change.actionId) pin = null;
        });
        if (pin && deleted.has(pin.message.id)) pin = null;
        if (previous === pin) return;
        if (banner) banner.remove();
        if (!pin) return;
        banner = document.createElement('div');
        banner.className = 'chat-pin';
        var author = document.createElement('bdi');
        author.textContent = pin.message.author;
        var body = document.createElement('bdi');
        body.textContent = pin.message.text;
        banner.append(status.dataset.pinned || 'Pinned message', ' ', author, ' ', body);
        log.before(banner);
    }

    function createRow(message) {
        var row = document.createElement('div');
        var author = document.createElement('b');
        author.dir = 'auto';
        author.textContent = message.author;
        if (message.kind === 'notice') {
            row.className = 'chat-event';
        } else {
            row.appendChild(author);
            (message.badges || []).forEach(function (label) {
                var badge = document.createElement('bdi');
                badge.textContent = ' [' + label + ']';
                row.appendChild(badge);
            });
            row.appendChild(document.createTextNode(' '));
        }
        var label = eventLabel(message.kind);
        if (label) {
            var badge = document.createElement('strong');
            badge.dir = 'auto';
            badge.textContent = label + (message.purchaseAmountText ? ' ' + message.purchaseAmountText : '');
            row.appendChild(badge);
            row.appendChild(document.createTextNode(' '));
            row.className = 'chat-event';
            if (Number.isInteger(message.color)) {
                var rgb = (message.color & 0xffffff).toString(16).padStart(6, '0');
                row.style.setProperty('--chat-color', '#' + rgb);
            }
        }
        var text = document.createElement('bdi');
        if (message.parts && message.parts.length) {
            message.parts.forEach(function (part) {
                appendPart(text, part, message.kind === 'sticker');
            });
        } else {
            text.textContent = message.text;
        }
        row.appendChild(text);
        row.authorId = message.authorId;
        row.timestampUsec = message.timestampUsec;
        return row;
    }

    // History and moderation. The Map follows the same order as the DOM.
    function collectRemovals(data) {
        var removed = (data.removedIds || []).slice();
        if (data.clearedAuthors && data.clearedAuthors.length) {
            var cleared = new Set(data.clearedAuthors);
            messages.forEach(function (row, id) {
                if (row.authorId && cleared.has(row.authorId)) removed.push(id);
            });
        }
        return { ids: removed, authors: cleared };
    }

    function removeMessages(removed) {
        // Keep moderation decisions for the lifetime of this page.
        removed.forEach(function (id) {
            deleted.add(id);
            if (messages.has(id)) {
                log.removeChild(messages.get(id));
                messages.delete(id);
            }
        });
    }

    function insertionIndex(order, incoming, index) {
        var message = incoming[index];
        var pos = order.length;
        if (message.timestampUsec != null) {
            // Untimed rows are not a boundary for a delayed message.
            for (var k = order.length - 1; k >= 0; k--) {
                var time = messages.get(order[k]).timestampUsec;
                if (time == null) continue;
                if (time <= message.timestampUsec) break;
                pos = k;
            }
        } else {
            for (var j = index + 1; j < incoming.length; j++) {
                if (messages.has(incoming[j].id)) {
                    pos = order.indexOf(incoming[j].id);
                    break;
                }
            }
        }
        return pos;
    }

    function mergeMessages(incoming) {
        // IDs are opaque. Merge late arrivals by time, using shared rows as
        // reference points when an upstream message lacks a timestamp.
        var order = Array.from(messages.keys());
        var reordered = false;
        incoming.forEach(function (message, index) {
            if (messages.has(message.id) || deleted.has(message.id)) return;
            if (message.timestampUsec == null && trimmed.has(message.id)) return;

            var row = createRow(message);
            var pos = insertionIndex(order, incoming, index);
            messages.set(message.id, row);
            if (pos === order.length) log.appendChild(row);
            else {
                log.insertBefore(row, messages.get(order[pos]));
                reordered = true;
            }
            order.splice(pos, 0, message.id);
        });
        if (reordered) messages = new Map(order.map(function (id) { return [id, messages.get(id)]; }));
    }

    function trimHistory() {
        while (messages.size > MAX_ROWS) {
            var oldest = messages.keys().next().value;
            trimmed.add(oldest);
            messages.delete(oldest);
            log.removeChild(log.firstChild);
        }
        // Bound the replay cache on long streams.
        while (trimmed.size > MAX_TRIMMED_IDS) trimmed.delete(trimmed.values().next().value);
    }

    function savePosition(changing) {
        var atBottom = !reading && nearBottom();
        // Remember the reading position by ID, even across a fresh snapshot.
        var anchors = [], previousTop;
        if (!atBottom && changing) {
            var top = log.getBoundingClientRect().top;
            messages.forEach(function (row, id) {
                if (!anchors.length) {
                    var rect = row.getBoundingClientRect();
                    if (rect.bottom <= top) return;
                    previousTop = rect.top;
                }
                anchors.push(id);
            });
        }
        return { atBottom: atBottom, anchors: anchors, previousTop: previousTop, top: top };
    }

    function restorePosition(position) {
        var anchors = position.anchors;
        var previousTop = position.previousTop;
        if (reading && reading.parentNode !== log) reading = null;
        if (position.atBottom) log.scrollTop = log.scrollHeight;
        else if (anchors.length) {
            var anchor = messages.get(anchors[0]);
            if (!anchor) {
                // The first visible message was deleted. Show its successor.
                var next = anchors.find(function (id) { return messages.has(id); });
                anchor = messages.get(next);
                previousTop = position.top;
            }
            if (anchor) {
                var offset = anchor.getBoundingClientRect().top - previousTop;
                log.scrollTop += offset;
            }
        }
    }

    // Apply one API batch. Capture the viewport before any DOM changes.
    function render(data) {
        var incoming = data.messages.filter(function (message) {
            return message.text.trim().length > 0 || eventLabel(message.kind);
        });
        var removed = collectRemovals(data);
        var position = savePosition(removed.ids.length || incoming.length);
        // Empty incremental batches mean silence. An empty fresh snapshot resets history.
        var replace = !continuation && messages.size && (incoming.length || data.continuation) &&
            !incoming.some(function (message) { return message.timestampUsec != null; });
        if (replace) {
            messages.clear();
            log.textContent = '';
        }
        removeMessages(removed.ids);
        updatePin(data.pins, removed.authors);
        mergeMessages(incoming);
        trimHistory();
        restorePosition(position);
    }

    // Polling, retries and terminal states.
    function now() {
        return typeof performance !== 'undefined' ? performance.now() : Date.now();
    }

    function paused() {
        var full = document.fullscreenElement;
        return !chat.open || document.hidden || (full && !full.contains(chat));
    }

    function schedule(delay) {
        nextPoll = now() + delay;
        timer = setTimeout(poll, delay);
    }

    function fail() {
        request = null;
        // Retry the same batch once before starting a fresh chat session.
        if (retrying) continuation = null;
        retrying = false;
        status.textContent = status.dataset.error;
        retry.hidden = false;
        schedule(retryDelay);
        retryDelay = Math.min(60000, retryDelay * 2);
    }

    function stopPolling() {
        if (pendingMode) {
            filter.value = mode;
            pendingMode = null;
        }
        ended = true;
        continuation = null;
        retrying = false;
        retryDelay = 2000;
        nextPoll = 0;
        status.textContent = wasAvailable ? status.dataset.ended : status.dataset.unavailable;
        retry.hidden = false;
    }

    function chatUrl() {
        var url = '/api/v1/live_chat/' + encodeURIComponent(video_data.id);
        if (continuation) url += '?continuation=' + encodeURIComponent(continuation);
        else if (pendingMode || mode) url += '?mode=' + (pendingMode || mode);

        var region = new URLSearchParams(window.location.search).get('region');
        if (region && /^[a-z]{2}$/i.test(region)) url += (url.includes('?') ? '&' : '?') + 'region=' + region;
        return url;
    }

    // Keep the current history and pin until a replacement batch is available.
    function commitMode(data) {
        var selected = data.mode === 'live' || data.mode === 'top' ? data.mode : pendingMode;
        if (selected && selected !== mode) {
            updatePin();
            messages.clear();
            trimmed.clear();
            log.textContent = '';
            reading = null;
            following = true;
            mode = selected;
        }
        pendingMode = null;
        if (mode) filter.value = mode;
        if (Array.isArray(data.modes)) {
            filter.hidden = !(data.modes.includes('top') && data.modes.includes('live'));
        }
    }

    function handleResponse() {
        // A cancelled request can finish after a mode change.
        if (request !== this) return;
        request = null;
        if (this.status === 404) return stopPolling();
        var data = this.response;
        if (this.status !== 200 || !data || !Array.isArray(data.messages)) return fail();

        if (!continuation && filter) {
            if (pendingMode && !data.continuation && !data.messages.length) return stopPolling();
            commitMode(data);
        }
        render(data);
        retrying = false;
        retryDelay = 2000;
        continuation = data.continuation;
        wasAvailable = wasAvailable || !!continuation || data.messages.length > 0;
        if (!continuation) return stopPolling();
        status.textContent = messages.size ? '' : status.dataset.waiting;
        pollInterval = helpers.clamp(data.timeoutMs || 5000, 1000, 60000);
        schedule(pollInterval);
    }

    function poll() {
        if (paused() || request || ended) return;
        clearTimeout(timer);
        // Avoid immediately repeating an aborted request on rapid tab switches.
        nextPoll = now() + pollInterval;
        if (!retry.hidden) {
            retry.hidden = true;
            retrying = true;
            status.textContent = status.dataset.loading;
        }

        if (!continuation) status.textContent = status.dataset.loading;
        request = new XMLHttpRequest();
        request.open('GET', chatUrl());
        request.responseType = 'json';
        request.timeout = 15000;
        request.onerror = request.ontimeout = function () {
            if (request === this) fail();
        };
        request.onload = handleResponse;
        request.send();
    }

    function update() {
        clearTimeout(timer);
        if (paused()) {
            if (request) request.abort();
            request = null;
            return;
        }
        if (ended || request) return;
        var remaining = nextPoll - now();
        if (remaining > 0) timer = setTimeout(poll, remaining);
        else poll();
    }

    // User actions and page visibility.
    if (filter) filter.addEventListener('change', function () {
        if (filter.value === (pendingMode || mode)) return;
        pendingMode = filter.value;
        clearTimeout(timer);
        if (request) request.abort();
        request = null;
        continuation = null;
        ended = retrying = false;
        retry.hidden = true;
        nextPoll = 0;
        retryDelay = 2000;
        poll();
    });

    retry.addEventListener('click', function () {
        ended = false;
        chat.querySelector('summary').focus();
        poll();
    });
    chat.addEventListener('toggle', function () {
        // Recheck initially unavailable chats, but keep ended history offline.
        if (!wasAvailable && chat.open) ended = false;
        update();
    });
    document.addEventListener('visibilitychange', update);
    document.addEventListener('fullscreenchange', update);
    chat.hidden = false;
    if (chat.open) poll();
})();
