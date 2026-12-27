import Foundation
import RootHelperKit

// Started by launchd when the app connects, and only then: there is no
// RunAtLoad and no KeepAlive, and it quits when the app hangs up. Run by hand
// it has no business doing anything.
guard getuid() == 0 else {
    FileHandle.standardError.write(Data("This runs from launchd, for System Data Unpacked.\n".utf8))
    exit(EPERM)
}

let service = RootHelperService(onIdle: { exit(0) })
let listener = NSXPCListener(machServiceName: RootHelperContract.machServiceName)
// Checked by the system for every connection, before the service sees it.
listener.setConnectionCodeSigningRequirement(RootHelperContract.appRequirement)
listener.delegate = service
listener.activate()
dispatchMain()
