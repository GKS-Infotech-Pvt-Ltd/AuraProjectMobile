import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import 'no_internet_screen.dart';

class WebViewScreen extends StatefulWidget {
  const WebViewScreen({super.key});

  @override
  State<WebViewScreen> createState() => _WebViewScreenState();
}

class _WebViewScreenState extends State<WebViewScreen> {
  static const String _homeUrl = 'https://auraprojects.zitrapps.com';

  late final WebViewController _controller;

  bool _hasConnection = true;
  DateTime? _currentBackPressTime;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  @override
  void initState() {
    super.initState();
    _requestInitialPermissions();
    _initWebView();
    _listenConnectivity();
  }

  @override
  void dispose() {
    _connectivitySub?.cancel();
    super.dispose();
  }

  // ---------------- PERMISSIONS ----------------

  Future<void> _requestInitialPermissions() async {
    // No startup runtime permissions needed.
  }

  // ---------------- INIT WEBVIEW ----------------

  void _initWebView() {
    late final PlatformWebViewControllerCreationParams params;

    if (Platform.isAndroid) {
      params = AndroidWebViewControllerCreationParams();
    } else if (Platform.isIOS) {
      params = WebKitWebViewControllerCreationParams(
        allowsInlineMediaPlayback: true,
        mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{},
      );
    } else {
      params = const PlatformWebViewControllerCreationParams();
    }

    final controller = WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..enableZoom(false)
      // JS channel: receives file-link URLs intercepted by the click listener.
      // This is the primary path on iOS where target=_blank links are silently
      // dropped by WKWebView and never reach onNavigationRequest.
      ..addJavaScriptChannel(
        'FlutterLinkHandler',
        onMessageReceived: (JavaScriptMessage message) async {
          final url = message.message;
          debugPrint('[WebView] 🔗 JS intercepted link: $url');
          if (url.isNotEmpty) {
            debugPrint('[WebView] 📥 Opening via FlutterLinkHandler: $url');
            await _downloadFile(url);
          }
        },
      )
      // JS channel: receives every SPA route change (pushState / popstate / hash).
      ..addJavaScriptChannel(
        'FlutterUrlLogger',
        onMessageReceived: (JavaScriptMessage message) {
          debugPrint('[WebView] 🗺️  SPA route → ${message.message}');
        },
      )
      // JS channel: receives blob file data as a base64 data-URL string.
      // Blob URLs (blob:https://...) only exist inside the WebView JS context
      // and cannot be fetched from Dart, so the JS side reads the blob and
      // passes the raw base64 data here for Flutter to save + open.
      ..addJavaScriptChannel(
        'FlutterBlobHandler',
        onMessageReceived: (JavaScriptMessage message) {
          debugPrint(
            '[WebView] 🪷 Blob data received (len=${message.message.length})',
          );
          _handleBlobData(message.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            debugPrint('[WebView] ▶️  Page started : $url');
            // Inject blob interceptor ASAP so we capture createObjectURL calls
            // before any page script can call revokeObjectURL.
            _injectBlobInterceptorJS();
            if (_shouldExitAutomatically(url)) {
              debugPrint('[WebView] 🚪 Auto-exit triggered by URL: $url');
              SystemNavigator.pop();
            }
          },
          onPageFinished: (url) {
            debugPrint('[WebView] ✅  Page finished: $url');
            _injectDownloadFixJS();
            _injectCameraFixJS();
          },
          onWebResourceError: (error) {
            debugPrint(
              '[WebView] ❌  Resource error | code: ${error.errorCode} | '
              'type: ${error.errorType} | desc: ${error.description} | '
              'url: ${error.url}',
            );
          },
          onNavigationRequest: (request) async {
            final url = request.url;

            // ── Blob URLs ──────────────────────────────────────────────────
            // blob: URLs only live inside the WebView JS context. We can't
            // fetch them from Dart, so we inject JS that reads the blob,
            // converts it to a base64 data-URL, and posts it to the
            // FlutterBlobHandler channel for Flutter to save & open.
            if (url.startsWith('blob:')) {
              debugPrint('[WebView] 🪷 Blob URL detected: $url');
              // Look up the blob data that was captured at createObjectURL time.
              // We CANNOT fetch() here because the web app may have already
              // called revokeObjectURL, making the blob inaccessible.
              final escapedUrl = url.replaceAll("'", "\\'");
              await _controller.runJavaScript("""(function(){
                  var data = window._blobDataMap && window._blobDataMap['$escapedUrl'];
                  if (data) {
                    if (window.FlutterBlobHandler) window.FlutterBlobHandler.postMessage(data);
                    delete window._blobDataMap['$escapedUrl'];
                  } else {
                    // Fallback: blob not yet cached, try direct fetch
                    // (works only if revokeObjectURL has NOT been called yet)
                    fetch('$escapedUrl')
                      .then(function(r){return r.blob();})
                      .then(function(b){
                        var rd=new FileReader();
                        rd.onload=function(){if(window.FlutterBlobHandler)window.FlutterBlobHandler.postMessage(rd.result);};
                        rd.readAsDataURL(b);
                      })
                      .catch(function(e){con
                      sole.error('[WebView] Blob cache miss + fetch failed:',e);});
                  }
                })();""");
              return NavigationDecision.prevent;
            }

            // ── Regular file downloads ─────────────────────────────────────
            // Fallback for Android (or same-frame navigations on iOS)
            if (await _shouldTreatAsDownload(url)) {
              debugPrint('[WebView] 📥 Download intercepted: $url');
              await _downloadFile(url);
              return NavigationDecision.prevent;
            }

            if (!url.startsWith('http')) {
              debugPrint('[WebView] 🚫 Blocked non-http URL: $url');
              return NavigationDecision.prevent;
            }

            debugPrint('[WebView] 🌐 Navigating to: $url');
            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadRequest(Uri.parse(_homeUrl));

    // ============ ANDROID SPECIFIC ============
    if (Platform.isAndroid) {
      final android = controller.platform as AndroidWebViewController;

      android.setMediaPlaybackRequiresUserGesture(false);
      android.setOnShowFileSelector(_handleFileSelection);
      android.setHorizontalScrollBarEnabled(false);
      android.setVerticalScrollBarEnabled(false);

      // Handle Android WebView permissions (Microphone, Geolocation)
      android.setOnPlatformPermissionRequest((request) async {
        final permissions = <Permission>[];

        for (final type in request.types) {
          if (type == WebViewPermissionResourceType.microphone) {
            permissions.add(Permission.microphone);
          }
        }

        if (permissions.isNotEmpty) {
          final result = await permissions.request();

          if (result.values.every((e) => e.isGranted)) {
            request.grant();
          } else {
            if (mounted) {
              _showPermissionDeniedDialog('Microphone');
            }
            request.deny();
          }
        } else {
          // No app-level permissions needed, grant directly
          request.grant();
        }
      });

      // ============ GEOLOCATION (ANDROID) ============
      android.setGeolocationPermissionsPromptCallbacks(
        // Location is not used in this app. Deny every geolocation request so
        // the app never asks for OS-level location permission.
        onShowPrompt: (request) async => const GeolocationPermissionsResponse(
          allow: false,
          retain: false,
        ),
      );
    }

    // ============ iOS SPECIFIC ============
    if (Platform.isIOS) {
      final webkit = controller.platform as WebKitWebViewController;

      // IMPORTANT: Keep this FALSE so that the left-edge swipe gesture is
      // routed through Flutter's PopScope → onPopInvokedWithResult → _handleBack().
      // When TRUE, WKWebView silently consumes all swipes (even with no history),
      // so PopScope never fires and the exit-toast never appears.
      // _handleBack() correctly calls goBack() when there is browser history,
      // so browser navigation still works — just without the native rubber-band
      // swipe animation.
      webkit.setAllowsBackForwardNavigationGestures(false);
    }

    _controller = controller;
  }

  // ---------------- JS FIXES ----------------

  /// Injected on every [onPageStarted] — as early as possible.
  ///
  /// Patches [URL.createObjectURL] so that every blob created by the web app
  /// is immediately read via [FileReader] and stored in [window._blobDataMap].
  /// This must happen BEFORE [revokeObjectURL] is called (which many apps do
  /// immediately after triggering the download), because once revoked the blob
  /// data is gone and cannot be fetched.
  Future<void> _injectBlobInterceptorJS() async {
    await _controller.runJavaScript(r'''
      (function() {
        if (window._blobInterceptorAttached) return;
        window._blobInterceptorAttached = true;
        window._blobDataMap = window._blobDataMap || {};

        // ── Patch createObjectURL ─────────────────────────────────────
        var _origCreate = URL.createObjectURL.bind(URL);
        URL.createObjectURL = function(blob) {
          var url = _origCreate(blob);
          try {
            var reader = new FileReader();
            reader.onload = function() {
              window._blobDataMap[url] = reader.result;
            };
            reader.readAsDataURL(blob);
          } catch(e) {
            console.warn('[WebView] BlobInterceptor: could not read blob', e);
          }
          return url;
        };

        // ── Patch revokeObjectURL ─────────────────────────────────────
        // Delay the actual revoke by 10 s so Flutter has time to retrieve
        // the cached data before it disappears.
        var _origRevoke = URL.revokeObjectURL.bind(URL);
        URL.revokeObjectURL = function(url) {
          setTimeout(function() {
            delete window._blobDataMap[url];
            _origRevoke(url);
          }, 10000);
        };
      })();
    ''');
  }

  Future<void> _injectDownloadFixJS() async {
    await _controller.runJavaScript(r'''
      (function() {
        // ── Scrollbar hiding ───────────────────────────────────────────
        if (!document.getElementById('_flutterScrollStyle')) {
          const style = document.createElement('style');
          style.id = '_flutterScrollStyle';
          style.innerHTML = '::-webkit-scrollbar{display:none}body{scrollbar-width:none;-ms-overflow-style:none}';
          document.head.appendChild(style);
        }

        // ── SPA route tracker ─────────────────────────────────────────
        // onNavigationRequest is never called for pushState/replaceState
        // navigation inside SPAs (React Router, Angular, Vue Router, etc.).
        // We patch history methods and listen to popstate/hashchange so
        // every URL change is reported to Flutter via FlutterUrlLogger.
        if (!window._flutterUrlTrackerAttached) {
          window._flutterUrlTrackerAttached = true;

          function reportUrl(label) {
            var msg = label + ' ' + window.location.href;
            if (window.FlutterUrlLogger) window.FlutterUrlLogger.postMessage(msg);
          }

          // Patch pushState
          var _origPush = history.pushState.bind(history);
          history.pushState = function(state, title, url) {
            _origPush(state, title, url);
            reportUrl('[pushState]');
          };

          // Patch replaceState
          var _origReplace = history.replaceState.bind(history);
          history.replaceState = function(state, title, url) {
            _origReplace(state, title, url);
            reportUrl('[replaceState]');
          };

          // Back / Forward navigation
          window.addEventListener('popstate', function() {
            reportUrl('[popstate]');
          });

          // Hash-based routing
          window.addEventListener('hashchange', function() {
            reportUrl('[hashchange]');
          });

          // Report the current URL right now (initial load)
          reportUrl('[initial]');
        }

        // ── File-extension pattern that triggers Flutter download handler ──
        // Matches URLs whose PATH ends with a known extension (ignores query string).
        const FILE_EXT = /\.(pdf|doc|docx|xls|xlsx|csv|zip|jpg|jpeg|png|gif|webp|mp4|mp3)$/i;
        // Also catch Supabase / S3 storage URLs regardless of extension.
        const STORAGE_HOST = /supabase\.co\/storage|s3\.amazonaws\.com|storage\.googleapis\.com/i;

        function isFileLink(url) {
          if (!url || url.startsWith('blob:') || url.startsWith('data:')) return false;
          try {
            const u = new URL(url);
            return FILE_EXT.test(u.pathname) || STORAGE_HOST.test(u.hostname + u.pathname);
          } catch(e) {
            return FILE_EXT.test(url);
          }
        }

        // ── Click interceptor (capture phase = fires before any other handler) ──
        // This is the KEY fix for iOS: WKWebView silently drops target=_blank
        // navigations without calling the Flutter navigationDelegate. By
        // intercepting the click here we bypass that limitation entirely.
        function readBlobAndSend(href) {
          fetch(href)
            .then(function(r) { return r.blob(); })
            .then(function(blob) {
              var reader = new FileReader();
              reader.onload = function() {
                if (window.FlutterBlobHandler)
                  window.FlutterBlobHandler.postMessage(reader.result);
              };
              reader.readAsDataURL(blob);
            })
            .catch(function(e) { console.error('BlobRead:', e); });
        }

        function onLinkClick(e) {
          var el = e.target;
          // Walk up the DOM to find the nearest <a> ancestor
          while (el && el.tagName !== 'A') el = el.parentElement;
          if (!el || !el.href) return;

          // Handle blob: URLs — look up from our pre-cached _blobDataMap.
          // The web app typically calls revokeObjectURL right after creating
          // the link, so fetch() would fail. Instead we retrieve the data
          // that our createObjectURL patch captured proactively.
          if (el.href.startsWith('blob:')) {
            e.preventDefault();
            e.stopImmediatePropagation();
            var cachedData = window._blobDataMap && window._blobDataMap[el.href];
            if (cachedData) {
              if (window.FlutterBlobHandler) window.FlutterBlobHandler.postMessage(cachedData);
              delete window._blobDataMap[el.href];
            } else {
              // Fallback if patch wasn't injected in time
              readBlobAndSend(el.href);
            }
            return;
          }

          // Handle regular file download URLs
          if (isFileLink(el.href)) {
            e.preventDefault();
            e.stopImmediatePropagation();
            if (window.FlutterLinkHandler) {
              window.FlutterLinkHandler.postMessage(el.href);
            }
          }
        }

        // Guard: only attach the listener once per page.
        if (!window._flutterLinkListenerAttached) {
          document.addEventListener('click', onLinkClick, true);
          window._flutterLinkListenerAttached = true;
        }

        // ── Patch window.open ─────────────────────────────────────────────
        // Many web apps open document/image links with:
        //   window.open(url, '_blank')   ← often triggered by a <button>
        // On iOS WKWebView this call is SILENTLY DROPPED — no click event,
        // no onNavigationRequest, nothing reaches Flutter. We intercept here
        // so blob URLs and file URLs are routed to the correct channel.
        if (!window._flutterWindowOpenPatched) {
          window._flutterWindowOpenPatched = true;
          var _origOpen = window.open;
          window.open = function(url, target, features) {
            try {
              if (url) {
                var urlStr = String(url);
                if (urlStr.startsWith('blob:')) {
                  var cached = window._blobDataMap && window._blobDataMap[urlStr];
                  if (cached) {
                    if (window.FlutterBlobHandler) window.FlutterBlobHandler.postMessage(cached);
                    delete window._blobDataMap[urlStr];
                  } else {
                    readBlobAndSend(urlStr);
                  }
                  return null;
                }
                if (isFileLink(urlStr)) {
                  if (window.FlutterLinkHandler) window.FlutterLinkHandler.postMessage(urlStr);
                  return null;
                }
              }
            } catch(err) { /* never break original behaviour */ }
            return _origOpen ? _origOpen.call(window, url, target, features) : null;
          };
        }

        // ── Also rewrite existing same-frame links as a belt-and-suspenders
        //    fallback so onNavigationRequest can still catch them on Android ──
        function rewriteLinks(root) {
          (root || document).querySelectorAll('a').forEach(function(a) {
            if (isFileLink(a.href)) {
              a.setAttribute('target', '_top');
            }
          });
        }
        rewriteLinks(document);

        // Watch for dynamically inserted links (SPA navigation)
        if (!window._flutterLinkObserver) {
          window._flutterLinkObserver = new MutationObserver(function(muts) {
            muts.forEach(function(m) {
              m.addedNodes.forEach(function(n) {
                if (n.nodeType === 1) rewriteLinks(n);
              });
            });
          });
          window._flutterLinkObserver.observe(document.body, { childList: true, subtree: true });
        }
      })();
    ''');
  }

  Future<void> _injectCameraFixJS() async {
    // Force camera input to accept="image/*" capture="environment" for photo only
    await _controller.runJavaScript('''
      (function() {
        // Find all file inputs
        const observer = new MutationObserver(function(mutations) {
          document.querySelectorAll('input[type="file"]').forEach(function(input) {
            // Check if it's meant for camera/image capture
            const accept = input.getAttribute('accept') || '';
            if (accept.includes('image') || accept.includes('camera') || input.hasAttribute('capture')) {
              // Force it to only accept images and use rear camera
              input.setAttribute('accept', 'image/*');
              input.setAttribute('capture', 'environment');
              // Remove video capture
              if (accept.includes('video')) {
                input.setAttribute('accept', 'image/*');
              }
            }
          });
        });
        
        observer.observe(document.body, {
          childList: true,
          subtree: true
        });
        
        // Also run once immediately
        document.querySelectorAll('input[type="file"]').forEach(function(input) {
          const accept = input.getAttribute('accept') || '';
          if (accept.includes('image') || accept.includes('camera') || input.hasAttribute('capture')) {
            input.setAttribute('accept', 'image/*');
            input.setAttribute('capture', 'environment');
            if (accept.includes('video')) {
              input.setAttribute('accept', 'image/*');
            }
          }
        });
      })();
    ''');
  }

  /// Returns true when the current URL is one of the root tab pages.
  /// Back-pressing on these should offer to exit the app.
  bool _isRootPage(String? url) {
    if (url == null) return false;
    const rootPages = [
      'https://auraprojects.zitrapps.com',
      'https://auraprojects.zitrapps.com/timesheet',
      'https://auraprojects.zitrapps.com/team-performance',
      'https://auraprojects.zitrapps.com/projects',
    ];
    final normalized = url.toLowerCase().replaceAll(RegExp(r'/$'), '');
    return rootPages.any((p) => normalized == p.toLowerCase());
  }

  bool _shouldExitAutomatically(String url) {
    final lowerUrl = url.toLowerCase();
    // Add any URLs that should automatically close the app here
    final exitKeywords = ['logout', 'exit', 'quit', 'signout'];
    return exitKeywords.any((k) => lowerUrl.contains(k));
  }

  void _showPermissionDeniedDialog(String permissionType) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Permission Required'),
        content: Text(
          '$permissionType permission is required for this feature. '
          'Please enable it in Settings.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              openAppSettings();
            },
            child: const Text('Open Settings'),
          ),
        ],
      ),
    );
  }

  // ---------------- DOWNLOAD DETECTION ----------------

  Future<bool> _shouldTreatAsDownload(String url) async {
    if (_isDownloadUrl(url) || _looksLikeDownloadByHint(url)) {
      return true;
    }

    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return false;
    }

    try {
      final uri = Uri.parse(url);
      return await _looksLikeDownloadByHead(uri);
    } catch (_) {
      return false;
    }
  }

  bool _isDownloadUrl(String url) {
    try {
      final uri = Uri.parse(url.toLowerCase());
      final path = uri.path;
      const exts = [
        '.pdf',
        '.doc',
        '.docx',
        '.xls',
        '.xlsx',
        '.csv',
        '.zip',
        '.jpg',
        '.jpeg',
        '.png',
      ];
      return exts.any((ext) => path.endsWith(ext));
    } catch (_) {
      return false;
    }
  }

  bool _looksLikeDownloadByHint(String url) {
    final lower = url.toLowerCase();
    const keywords = [
      'download',
      'export',
      'report',
      'invoice',
      'statement',
      'attachment',
      'csv',
      'pdf',
    ];
    try {
      final uri = Uri.parse(lower);
      return keywords.any((k) => uri.path.contains(k) || uri.query.contains(k));
    } catch (_) {
      return keywords.any(lower.contains);
    }
  }

  Future<bool> _looksLikeDownloadByHead(Uri uri) async {
    final client = HttpClient();
    try {
      final request =
          await client.headUrl(uri).timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      final response = await request.close().timeout(
            const Duration(seconds: 4),
          );

      if (response.isRedirect) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location != null && _isDownloadUrl(location)) {
          return true;
        }
      }

      final contentDisposition =
          response.headers.value('content-disposition') ?? '';
      if (contentDisposition.toLowerCase().contains('attachment') ||
          contentDisposition.toLowerCase().contains('filename=')) {
        return true;
      }

      final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
      if (contentType == null) return false;

      final lower = contentType.toLowerCase();
      const fileTypes = [
        'application/pdf',
        'application/vnd.ms-excel',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'application/msword',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/zip',
        'application/octet-stream',
      ];
      return fileTypes.any(lower.contains);
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _downloadFile(String url) async {
    try {
      final uri = Uri.parse(url);
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open file link')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Failed to handle file link')),
        );
      }
    }
  }

  /// Called by the FlutterBlobHandler JS channel.
  /// [dataUrl] is a base64 data-URL like: `data:application/pdf;base64,XXXX`
  /// We decode it, save to the app cache dir, then open with OpenFilex.
  Future<void> _handleBlobData(String dataUrl) async {
    try {
      final commaIdx = dataUrl.indexOf(',');
      if (commaIdx == -1) {
        debugPrint('[WebView] ❌ Blob: unexpected data-URL format');
        return;
      }

      // "data:application/pdf;base64"
      final header = dataUrl.substring(5, commaIdx); // strip "data:"
      final parts = header.split(';');
      final mimeType = parts.isNotEmpty ? parts[0] : 'application/octet-stream';
      final base64Data = dataUrl.substring(commaIdx + 1);

      final bytes = base64Decode(base64Data);
      final ext = _extensionFromMime(mimeType);
      final fileName = 'download_${DateTime.now().millisecondsSinceEpoch}$ext';

      // iOS: UIDocumentInteractionController (used by open_filex) needs a
      // stable, sandboxed directory — the system temp dir is not reliable.
      // Android: Temporary directory is fine; open_filex uses FileProvider.
      final Directory saveDir = Platform.isIOS
          ? await getApplicationDocumentsDirectory()
          : await getTemporaryDirectory();
      final file = File('${saveDir.path}/$fileName');
      await file.writeAsBytes(bytes, flush: true);

      debugPrint(
        '[WebView] 💾 Blob saved: ${file.path} ($mimeType, ${bytes.length} bytes)',
      );

      final result = await OpenFilex.open(file.path, type: mimeType);
      debugPrint(
        '[WebView] 📂 OpenFilex result: ${result.type} — ${result.message}',
      );

      if (result.type != ResultType.done && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open file: ${result.message}')),
        );
      }
    } catch (e) {
      debugPrint('[WebView] ❌ Blob handling error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Failed to open downloaded file')),
        );
      }
    }
  }

  String _extensionFromMime(String mimeType) {
    const map = {
      'application/pdf': '.pdf',
      'application/vnd.ms-excel': '.xls',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet':
          '.xlsx',
      'application/msword': '.doc',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
          '.docx',
      'application/zip': '.zip',
      'application/octet-stream': '.bin',
      'image/jpeg': '.jpg',
      'image/png': '.png',
      'image/gif': '.gif',
      'image/webp': '.webp',
      'text/csv': '.csv',
      'text/plain': '.txt',
    };
    return map[mimeType] ?? '.bin';
  }

  // ---------------- FILE UPLOAD ----------------

  Future<List<String>> _handleFileSelection(FileSelectorParams params) async {
    final allowsMultiple = params.mode == FileSelectorMode.openMultiple;

    List<XFile> files = [];

    if (allowsMultiple) {
      files = await openFiles();
    } else {
      final file = await openFile();
      if (file != null) files = [file];
    }

    return files.map((f) => 'file://${f.path}').toList();
  }

  // ---------------- CONNECTIVITY ----------------

  void _listenConnectivity() {
    _connectivitySub = Connectivity().onConnectivityChanged.listen((_) async {
      final result = await Connectivity().checkConnectivity();
      if (mounted) {
        setState(
          () => _hasConnection = !result.contains(ConnectivityResult.none),
        );
      }
    });
  }

  // ---------------- BACK BUTTON ----------------

  void _showBottomToast(String msg) {
    final overlay = Overlay.of(context);
    late OverlayEntry entry;

    entry = OverlayEntry(
      builder: (_) => Positioned(
        bottom: 80,
        left: 20,
        right: 20,
        child: Center(
          child: Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(28),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.3),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.exit_to_app_rounded,
                    color: Colors.white70,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Text(
                    msg,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    overlay.insert(entry);
    Future.delayed(const Duration(milliseconds: 2000), entry.remove);
  }

  Future<void> _handleBack() async {
    final currentUrl = await _controller.currentUrl();

    // On root/tab pages — use double-tap-to-exit toast
    if (_isRootPage(currentUrl)) {
      _triggerExitToast();
      return;
    }

    // Navigate back in WebView history if possible
    if (await _controller.canGoBack()) {
      _controller.goBack();
      return;
    }

    // No history left — also use double-tap-to-exit toast
    _triggerExitToast();
  }

  void _triggerExitToast() {
    final now = DateTime.now();
    if (_currentBackPressTime == null ||
        now.difference(_currentBackPressTime!) > const Duration(seconds: 2)) {
      _currentBackPressTime = now;
      _showBottomToast('Press back again to exit');
      return;
    }
    SystemNavigator.pop();
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    if (!_hasConnection) {
      return NoInternetScreen(onRetry: () {});
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) => _handleBack(),
      child: Scaffold(
        body: SafeArea(child: WebViewWidget(controller: _controller)),
      ),
    );
  }
}
