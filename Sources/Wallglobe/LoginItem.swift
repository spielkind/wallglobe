import ServiceManagement

/// Launch at login: the app's own login item (`SMAppService.mainApp`), or a stand-in in tests.
struct LoginItem {
    var status: () -> SMAppService.Status
    var register: () throws -> Void
    var unregister: () throws -> Void
    /// System Settings → General → Login Items & Extensions, where a login item waiting for approval is allowed.
    var openSettings: () -> Void

    static var main: LoginItem {
        LoginItem(
            status: { SMAppService.mainApp.status }, register: { try SMAppService.mainApp.register() },
            unregister: { try SMAppService.mainApp.unregister() }, openSettings: { SMAppService.openSystemSettingsLoginItems() })
    }
}
