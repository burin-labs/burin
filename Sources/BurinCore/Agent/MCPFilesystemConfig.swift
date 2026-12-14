import Foundation

public enum MCPFilesystemConfig {
    private static let filesystemPackage = "@modelcontextprotocol/server-filesystem"

    public static func normalizedArguments(
        _ args: [String],
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> [String] {
        guard args.contains(where: isFilesystemPackageRef) else {
            return args
        }

        let rootIndexes = Set(args.indices.filter { index in
            let arg = args[index]
            return !arg.hasPrefix("-") && !isFilesystemPackageRef(arg)
        })

        guard !rootIndexes.isEmpty else {
            return directoryExists(projectRoot, fileManager: fileManager) ? args + [projectRoot] : args
        }

        var validRoots: [String] = []
        for index in args.indices where rootIndexes.contains(index) {
            let root = args[index]
            if directoryExists(root, fileManager: fileManager) {
                validRoots.append(root)
            }
        }

        if validRoots.count == rootIndexes.count {
            return args
        }
        if validRoots.isEmpty, directoryExists(projectRoot, fileManager: fileManager) {
            validRoots = [projectRoot]
        }
        guard !validRoots.isEmpty else {
            return args
        }

        let prefix = args.enumerated().compactMap { index, arg in
            rootIndexes.contains(index) ? nil : arg
        }
        return prefix + validRoots
    }

    private static func isFilesystemPackageRef(_ arg: String) -> Bool {
        arg == filesystemPackage || arg.hasSuffix("/server-filesystem")
    }

    private static func directoryExists(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
