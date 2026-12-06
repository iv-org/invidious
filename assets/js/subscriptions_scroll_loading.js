'use strict';

(function () {
    function subscriptions_setup() {
        var items = document.getElementById('subscription-items');
        var loading = document.getElementById('subscriptions-loading');
        var sentinel = document.getElementById('subscriptions-sentinel');
        var error_message = document.getElementById('subscriptions-error');

        if (!items || !sentinel) {
            return;
        }

        var page = parseInt(sentinel.getAttribute('data-page') || '1', 10);
        var max_results = parseInt(sentinel.getAttribute('data-max-results') || '', 10);
        var has_more = sentinel.getAttribute('data-has-more') === 'true';
        var notifications_acked = parseInt(sentinel.getAttribute('data-notifications-acked') || '0', 10);
        var is_loading = false;
        var retry_timer = null;
        var pending_batch = null;

        if (isNaN(notifications_acked) || notifications_acked < 0) {
            notifications_acked = 0;
        }

        if (!isNaN(max_results) && max_results <= 0) {
            has_more = false;
        }

        function get_url(next_page) {
            var url = '/feed/subscriptions?format=html&page=' + next_page;
            if (max_results > 0) {
                url += '&max_results=' + encodeURIComponent(max_results);
            }
            if (notifications_acked > 0) {
                url += '&notifications_acked=' + encodeURIComponent(notifications_acked);
            }
            return url;
        }

        function show_error(message) {
            if (!error_message) {
                return;
            }
            error_message.textContent = message;
            error_message.hidden = false;
        }

        function hide_error() {
            if (error_message) {
                error_message.hidden = true;
            }
        }

        function acknowledge_notifications(ids, notifications_acked_after, on_success) {
            var next_acked = typeof notifications_acked_after === 'number'
                ? notifications_acked_after
                : notifications_acked + (ids ? ids.length : 0);

            if (!ids || ids.length === 0) {
                notifications_acked = next_acked;
                on_success();
                return;
            }

            var url = '/feed/subscriptions?format=html&ack_notifications=' + encodeURIComponent(ids.join(','));
            helpers.xhr('GET', url, {retries: 3, entity_name: 'notification acknowledgement'}, {
                on200: function () {
                    notifications_acked = next_acked;
                    on_success();
                },
                onNon200: handle_error,
                onTotalFail: handle_error
            });
        }

        function finish_pending_batch(batch) {
            if (pending_batch !== batch) {
                return;
            }

            pending_batch = null;

            if (batch.content_html && batch.content_html !== '') {
                items.insertAdjacentHTML('beforeend', batch.content_html);
                init_item_handlers(items);
            }

            page = batch.page;
            has_more = batch.has_more;

            if (!has_more) {
                observer.disconnect();
                sentinel.hidden = true;
            }

            is_loading = false;
            if (loading) loading.hidden = true;
            rearm_observer();
        }

        function acknowledge_pending_batch() {
            var batch = pending_batch;
            if (!batch) {
                return;
            }

            acknowledge_notifications(batch.notification_ids, batch.notifications_acked_after, function () {
                finish_pending_batch(batch);
            });
        }

        function init_item_handlers(root) {
            root.querySelectorAll('[data-onsubmit="return_false"]').forEach(function (el) {
                el.onsubmit = function () { return false; };
            });
            root.querySelectorAll('[data-onclick="mark_watched"]').forEach(function (el) {
                el.onclick = function () { mark_watched(el); };
            });
            root.querySelectorAll('[data-onclick="mark_unwatched"]').forEach(function (el) {
                el.onclick = function () { mark_unwatched(el); };
            });
        }

        function rearm_observer() {
            if (!has_more) {
                return;
            }
            observer.unobserve(sentinel);
            observer.observe(sentinel);
        }

        function handle_error() {
            show_error('Could not load more subscriptions.');
            is_loading = false;
            if (loading) loading.hidden = true;

            if (has_more && retry_timer === null) {
                retry_timer = setTimeout(function () {
                    retry_timer = null;
                    rearm_observer();
                }, 5000);
            }
        }

        function load_more() {
            if (is_loading || !has_more) {
                return;
            }

            if (retry_timer !== null) {
                clearTimeout(retry_timer);
                retry_timer = null;
            }

            is_loading = true;
            hide_error();
            if (loading) loading.hidden = false;

            if (pending_batch) {
                acknowledge_pending_batch();
                return;
            }

            var next_page = page + 1;

            helpers.xhr('GET', get_url(next_page), {}, {
                on200: function (response) {
                    pending_batch = {
                        page: next_page,
                        content_html: response ? response.contentHtml : null,
                        notification_ids: response ? response.notificationIds : null,
                        notifications_acked_after: response ? response.notificationsAcked : null,
                        has_more: response && response.hasMore === true
                    };

                    acknowledge_pending_batch();
                },
                onNon200: handle_error,
                onError: handle_error,
                onTimeout: handle_error
            });
        }

        if (loading) loading.hidden = true;

        if (!has_more) {
            sentinel.hidden = true;
            return;
        }

        var observer = new IntersectionObserver(function (entries) {
            if (!entries[0] || !entries[0].isIntersecting) {
                return;
            }
            load_more();
        }, {
            rootMargin: '300px'
        });

        observer.observe(sentinel);
    }

    subscriptions_setup();
})();
