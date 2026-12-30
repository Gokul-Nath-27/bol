// swift-tools-version:5.9
import PackageDescription

let package = Package(
	name: "Bol",
	platforms: [.macOS(.v13)],
	products: [
		.executable(name: "Bol", targets: ["Bol"]),
		.executable(name: "bol-remote-dev", targets: ["RemoteDev"]),
	],
	targets: [
		.target(name: "RemoteBridge", path: "src/remote-bridge"),
		.executableTarget(name: "RemoteDev", dependencies: ["RemoteBridge"], path: "src/remote-dev"),
		.executableTarget(
			name: "Bol",
			dependencies: ["RemoteBridge"],
			path: "src/swift",
			linkerSettings: [
				.linkedFramework("AppKit"),
				.linkedFramework("AVFoundation"),
				.linkedFramework("ServiceManagement"),
			]
		),
		.testTarget(name: "BolTests", dependencies: ["Bol"], path: "tests/swift"),
		.testTarget(name: "RemoteBridgeTests", dependencies: ["RemoteBridge"], path: "tests/remote-bridge"),
	]
)
