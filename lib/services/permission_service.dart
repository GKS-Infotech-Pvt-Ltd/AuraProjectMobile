class PermissionService {
  /// Requests only the permissions needed at app launch:
  ///
  /// Note: Storage / photos permission is intentionally NOT requested here.
  /// Requesting Permission.photos at startup causes Android to immediately
  /// open the system photo picker UI. It is requested on-demand instead,
  /// inside the WebView file selector handler when the user taps a file input.
  Future<void> requestAppPermissions() async {
    // No startup runtime permissions needed.
  }
}
