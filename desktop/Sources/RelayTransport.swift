import Foundation

struct CommandReply {
    let output: String
    let succeeded: Bool
    // False if we lost the channel without evidence that the remote process exited.
    let terminated: Bool
}

protocol RelayTransport: AnyObject {
    func connect() throws
    func prepareDirectory() throws
    func upload(file: URL, name: String) throws
    // Throw only before sending. Return a partial reply once execution may have started.
    func execute(_ command: String) throws -> CommandReply
    func remove(name: String) throws
    func close()
}
