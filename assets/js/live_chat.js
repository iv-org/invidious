'use strict';

(function () {
    // Start at poll() for transport, render() for a batch, createRow() for a post.
    var MAX_ROWS = 150;
    var MAX_REPLAY_IDS = 10000;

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
    var nativeFullscreen;
    var following = true;
    var reading;

    function nearBottom() {
        return log.scrollHeight - log.clientHeight - log.scrollTop < 8;
    }

    function hasUnreadText(row) {
        return row.scrollHeight - row.clientHeight - row.scrollTop > 1;
    }

    // A long post can scroll independently while the log is still at the bottom.
    log.addEventListener('scroll', function (event) {
        if (!chat.open || !log.clientHeight) return;
        var row = event.target;
        if (row === log) {
            if (!nearBottom()) reading = null;
        } else if (row.parentNode === log) {
            reading = hasUnreadText(row) ? row : null;
        }
        following = !reading && nearBottom();
    }, true);
    // Only scrollable rows need a separate keyboard stop.
    function updateFocus(row) {
        if (row.scrollHeight > row.clientHeight) row.tabIndex = 0;
        else row.removeAttribute('tabindex');
    }

    if (typeof ResizeObserver !== 'undefined') {
        var resize = new ResizeObserver(function (entries) {
            entries.forEach(function (entry) {
                var row = entry.target;
                if (row === log) {
                    if (chat.open && following) log.scrollTop = log.scrollHeight;
                } else if (row.parentNode === log) updateFocus(row);
                else resize.unobserve(row);
            });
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
        if (!part.image || !/^\/(?:ggpht\/(?:ytc\/)?|live_chat_image\/)[A-Za-z0-9_=-]+$/.test(part.image)) {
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
            // The fallback can wrap above the reader's current post.
            var position = chat.open && log.contains(image) && savePosition(true);
            image.remove();
            fallback.className = '';
            fallback.removeAttribute('aria-hidden');
            if (position) {
                updateFocus(text.parentNode);
                restorePosition(position);
            }
        };
        image.src = part.image;
        text.appendChild(image);
        text.appendChild(fallback);
    }

    function updatePin(changes, cleared, reset, replacements) {
        var previous = pin;
        if (reset || (pin && cleared && cleared.has(pin.message.authorId))) pin = null;
        (changes || []).forEach(function (change) {
            if (change.message) pin = change;
            else if (pin && pin.actionId === change.actionId) pin = null;
        });
        if (pin && deleted.has(pin.message.id)) pin = null;
        // The pinned post may already be outside the visible history.
        (replacements || []).forEach(function (change) {
            if (!pin || change.targetId !== pin.message.id) return;
            var edited = Object.assign({}, pin.message, change.message);
            edited.id = change.targetId;
            edited.author = edited.author || pin.message.author;
            edited.authorId = edited.authorId || pin.message.authorId;
            pin = { actionId: pin.actionId, message: edited };
        });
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
        row.author = message.author;
        row.timestampUsec = message.timestampUsec;
        if (resize) resize.observe(row);
        else row.tabIndex = 0;
        return row;
    }

    // History and moderation. The Map follows the same order as the DOM.
    function collectRemovals(data) {
        var removed = (data.removedIds || []).slice();
        if (data.clearedAuthors && data.clearedAuthors.length) {
            var cleared = new Set(data.clearedAuthors);
            // The server explicitly lists posts preceding a clear in removedIds.
            // Other posts in this batch survived it, even on a repeated batch.
            var received = new Set(data.messages.map(function (message) { return message.id; }));
            messages.forEach(function (row, id) {
                if (row.authorId && cleared.has(row.authorId) && !received.has(id)) removed.push(id);
            });
        }
        return { ids: removed, authors: cleared };
    }

    function removeMessages(removed) {
        removed.forEach(function (id) {
            deleted.delete(id);
            deleted.add(id);
            if (messages.has(id)) {
                log.removeChild(messages.get(id));
                messages.delete(id);
            }
        });
    }

    function insertionIndex(order, message) {
        var pos = order.length;
        // Untimed rows are not a boundary for a delayed message.
        for (var k = order.length - 1; k >= 0; k--) {
            var time = messages.get(order[k]).timestampUsec;
            if (time == null) continue;
            if (time <= message.timestampUsec) break;
            pos = k;
        }
        return pos;
    }

    function replaceMessages(replacements) {
        (replacements || []).forEach(function (change) {
            var previous = messages.get(change.targetId);
            if (!previous) return;
            var row = createRow(Object.assign({}, change.message, {
                author: change.message.author || previous.author
            }));
            row.timestampUsec = previous.timestampUsec;
            row.authorId = row.authorId || previous.authorId;
            var focused = document.activeElement === previous;
            var offset = previous.scrollTop;
            previous.replaceWith(row);
            if (offset) row.scrollTop = offset;
            if (reading === previous) reading = row;
            if (focused) {
                updateFocus(row);
                (row.tabIndex === 0 ? row : log).focus({ preventScroll: true });
            }
            messages.set(change.targetId, row);
        });
    }

    function mergeMessages(incoming) {
        var order = Array.from(messages.keys());
        var reordered = false;
        function insert(message, pos) {
            var row = createRow(message);
            messages.set(message.id, row);
            if (pos === order.length) log.appendChild(row);
            else {
                log.insertBefore(row, messages.get(order[pos]));
                reordered = true;
            }
            order.splice(pos, 0, message.id);
        }

        // Insert timed rows first so a delayed post can anchor an untimed notice.
        incoming.forEach(function (message) {
            if (message.timestampUsec == null || messages.has(message.id) || deleted.has(message.id) || trimmed.has(message.id)) return;
            insert(message, insertionIndex(order, message));
        });
        var next;
        for (var i = incoming.length - 1; i >= 0; i--) {
            var message = incoming[i];
            if (!messages.has(message.id)) {
                if (deleted.has(message.id) || trimmed.has(message.id)) continue;
                insert(message, next == null ? order.length : order.indexOf(next));
            }
            next = message.id;
        }
        if (reordered) messages = new Map(order.map(function (id) { return [id, messages.get(id)]; }));
    }

    function trimHistory(position) {
        while (messages.size > MAX_ROWS) {
            var oldest = messages.keys().next().value;
            // If a burst pushes the reader out of history, keep the oldest
            // remaining context instead of skipping straight to the newest row.
            if (reading === log.firstChild) {
                position.atBottom = false;
                following = false;
            }
            trimmed.add(oldest);
            messages.delete(oldest);
            log.removeChild(log.firstChild);
        }
        // Bound both replay caches after applying all moderation in this batch.
        while (trimmed.size > MAX_REPLAY_IDS) trimmed.delete(trimmed.values().next().value);
        while (deleted.size > MAX_REPLAY_IDS) deleted.delete(deleted.values().next().value);
    }

    function savePosition(changing) {
        var atBottom = nearBottom();
        // Remember the reading position by ID, even across a fresh snapshot.
        var anchors = [], earlier = [], previousTop;
        if ((!atBottom || reading) && changing) {
            var top = log.getBoundingClientRect().top;
            messages.forEach(function (row, id) {
                if (!anchors.length) {
                    var rect = row.getBoundingClientRect();
                    if (rect.bottom <= top) {
                        earlier.push(id);
                        return;
                    }
                    // A pin can move the whole log within the page.
                    previousTop = rect.top - top;
                }
                anchors.push(id);
            });
        }
        return { atBottom: atBottom, anchors: anchors, earlier: earlier, previousTop: previousTop };
    }

    function restorePosition(position) {
        var anchors = position.anchors;
        var previousTop = position.previousTop;
        // Moderation can remove the row, and edits or image fallbacks can shorten it.
        if (reading && (reading.parentNode !== log || !hasUnreadText(reading))) reading = null;
        if (position.atBottom && !reading) {
            following = true;
            log.scrollTop = log.scrollHeight;
        } else if (anchors.length) {
            var anchor = messages.get(anchors[0]);
            if (!anchor) {
                // The first visible message was deleted. Show its successor.
                var next = anchors.find(function (id) { return messages.has(id); });
                anchor = messages.get(next);
                previousTop = 0;
            }
            if (anchor) {
                var offset = anchor.getBoundingClientRect().top - log.getBoundingClientRect().top - previousTop;
                log.scrollTop += offset;
            } else {
                // If moderation removed the entire tail, stay by the last surviving post.
                var prior = position.earlier.reverse().find(function (id) { return messages.has(id); });
                if (prior) {
                    log.scrollTop += messages.get(prior).getBoundingClientRect().bottom - log.getBoundingClientRect().bottom;
                } else log.scrollTop = 0;
            }
        }
    }

    // Apply one API batch. Capture the viewport before any DOM changes.
    function render(data, fresh) {
        var seen = new Set();
        var incoming = data.messages.filter(function (message) {
            // Keep the first occurrence before inserting notices in reverse order.
            if (seen.has(message.id) || (!message.text.trim() && !eventLabel(message.kind))) return false;
            seen.add(message.id);
            return true;
        });
        var removed = collectRemovals(data);
        var position = savePosition(removed.ids.length || incoming.length || (data.replacements && data.replacements.length));
        // A quiet reconnect is not evidence of a reset. Only a confirmed
        // filter change replaces the existing history.
        removeMessages(removed.ids);
        updatePin(data.pins, removed.authors, fresh, data.replacements);
        mergeMessages(incoming);
        replaceMessages(data.replacements);
        trimHistory(position);
        restorePosition(position);
    }

    // Polling, retries and terminal states.
    function now() {
        return typeof performance !== 'undefined' ? performance.now() : Date.now();
    }

    function paused() {
        var full = document.fullscreenElement;
        return !chat.open || document.hidden || (nativeFullscreen && nativeFullscreen.isConnected) ||
            (full && !full.contains(chat));
    }

    function schedule(delay) {
        nextPoll = now() + delay;
        timer = setTimeout(poll, delay);
    }

    function fail() {
        request = null;
        // Transport failures and overload say nothing about the cursor's validity.
        status.textContent = status.dataset.error;
        retry.hidden = false;
        schedule(retryDelay);
        retryDelay = Math.min(60000, retryDelay * 2);
    }

    function stopPolling(recheck) {
        if (pendingMode) {
            filter.value = mode;
            pendingMode = null;
        }
        ended = true;
        continuation = null;
        retryDelay = 2000;
        nextPoll = 0;
        status.textContent = wasAvailable ? status.dataset.ended : status.dataset.unavailable;
        retry.hidden = false;
        if (recheck && !wasAvailable) {
            ended = false;
            schedule(60000);
        }
    }

    function chatUrl() {
        var url = '/api/v1/live_chat/' + encodeURIComponent(video_data.id);
        if (pendingMode) url += '?mode=' + pendingMode;
        else if (continuation) url += '?continuation=' + encodeURIComponent(continuation);
        else if (mode) url += '?mode=' + mode;

        var region = new URLSearchParams(window.location.search).get('region');
        if (region && /^[a-z]{2}$/i.test(region)) url += (url.includes('?') ? '&' : '?') + 'region=' + region;
        return url;
    }

    // Keep the current history and pin until a replacement batch is available.
    function commitMode(data) {
        var selected = data.mode === 'live' || data.mode === 'top' ? data.mode : null;
        if (selected && selected !== mode) {
            updatePin(null, null, true);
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
        // Only a rejected continuation requires a fresh snapshot. Transient
        // failures must resume from the last batch, including moderation events.
        if (this.status === 410 && continuation && !pendingMode) {
            continuation = null;
            return fail();
        }
        if (this.status === 404) return stopPolling(true);
        if (this.status >= 400 && this.status < 500 && ![408, 425, 429].includes(this.status)) {
            stopPolling();
            status.textContent = status.dataset.error;
            return;
        }
        var data = this.response;
        if (this.status !== 200 || !data || !Array.isArray(data.messages)) return fail();

        if ((pendingMode || !continuation) && filter) {
            var emptyEnd = !data.continuation && !data.messages.length;
            // A rejected filter may still carry final moderation events.
            if (emptyEnd && (pendingMode || mode)) {
                render(data);
                if (!continuation) return stopPolling();
            }
            // A reconnect may fall back to Top Chat. Only an explicit switch
            // may replace the selected history with another filter's snapshot.
            if (!pendingMode && mode && data.mode !== mode) return fail();
            if (pendingMode && (data.mode !== pendingMode || emptyEnd)) {
                // Resume the original session when the requested filter is unavailable.
                filter.value = mode;
                pendingMode = null;
                retryDelay = 2000;
                status.textContent = status.dataset.error;
                return schedule(pollInterval);
            }
            commitMode(data);
        }
        render(data, !continuation && !!(data.continuation || data.messages.length));
        retryDelay = 2000;
        continuation = data.continuation;
        wasAvailable = wasAvailable || !!continuation || data.messages.length > 0;
        if (!continuation) return stopPolling(true);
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
            status.textContent = status.dataset.loading;
        }

        if (!continuation || pendingMode) status.textContent = status.dataset.loading;
        request = new XMLHttpRequest();
        request.open('GET', chatUrl());
        request.responseType = 'json';
        // Allow 5s checkout and two 10s connect + 10s read attempts per
        // upstream call, plus queue and transport time. A filter may reload.
        var calls = mode || pendingMode ? 3 : 2;
        if (continuation && !pendingMode) calls = 1;
        request.timeout = calls * 45000 + 5000;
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
        ended = false;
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
        if (!wasAvailable && chat.open && !retry.hidden && status.textContent === status.dataset.unavailable) {
            ended = false;
            nextPoll = 0;
        }
        update();
    });
    document.addEventListener('visibilitychange', update);
    document.addEventListener('fullscreenchange', update);
    // Capture native iOS video events even for a dynamically inserted SABR player.
    document.addEventListener('webkitbeginfullscreen', function (event) {
        nativeFullscreen = event.target;
        update();
    }, true);
    document.addEventListener('webkitendfullscreen', function () {
        nativeFullscreen = null;
        update();
    }, true);
    chat.hidden = false;
    if (chat.open) poll();
})();
