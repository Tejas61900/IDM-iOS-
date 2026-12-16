import Foundation

enum MediaSnifferScript {
    static let source: String = """
    (function() {
        if (window.__idmSnifferInstalled) return;
        window.__idmSnifferInstalled = true;

        var seen = new Set();
        var mediaRegex = /\\.(m3u8|mp4|m4v|mov|webm|mkv|mp3|m4a|aac|flac|zip|rar|7z|pdf|ipa|apk|iso)(\\?.*)?$/i;

        function report(url, mime) {
            if (!url || typeof url !== 'string') return;
            try {
                var abs = new URL(url, window.location.href).href;
                if (!abs.startsWith('http')) return;
                if (seen.has(abs)) return;
                var lower = abs.toLowerCase();
                var isMedia = mediaRegex.test(lower) ||
                    (mime && (mime.indexOf('video') !== -1 || mime.indexOf('audio') !== -1 || mime.indexOf('mpegurl') !== -1));
                if (!isMedia) return;
                seen.add(abs);
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mediaSniffer) {
                    window.webkit.messageHandlers.mediaSniffer.postMessage({
                        url: abs,
                        title: document.title || '',
                        mime: mime || ''
                    });
                }
            } catch (e) {}
        }

        function scanDOM() {
            var elems = document.querySelectorAll('video, audio, source');
            for (var i = 0; i < elems.length; i++) {
                var el = elems[i];
                if (el.src) report(el.src, el.type || '');
                if (el.currentSrc) report(el.currentSrc, el.type || '');
            }
        }

        var origFetch = window.fetch;
        if (origFetch) {
            window.fetch = function(input, init) {
                var u = typeof input === 'string' ? input : (input && input.url ? input.url : '');
                report(u, '');
                return origFetch.apply(this, arguments).then(function(res) {
                    try {
                        var ct = res.headers ? (res.headers.get('content-type') || '') : '';
                        report(res.url || u, ct);
                    } catch (e) {}
                    return res;
                });
            };
        }

        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
            this.__idmUrl = url;
            report(url, '');
            return origOpen.apply(this, arguments);
        };

        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function() {
            this.addEventListener('load', function() {
                try {
                    var ct = this.getResponseHeader('content-type') || '';
                    report(this.responseURL || this.__idmUrl, ct);
                } catch (e) {}
            });
            return origSend.apply(this, arguments);
        };

        document.addEventListener('DOMContentLoaded', scanDOM);
        setInterval(scanDOM, 2000);
    })();
    """
}
