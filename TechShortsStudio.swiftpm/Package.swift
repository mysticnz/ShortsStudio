// swift-tools-version: 5.9

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "TechShortsStudio",
    platforms: [
        .iOS("16.0")
    ],
    products: [
        .iOSApplication(
            name: "TechShortsStudio",
            targets: ["AppModule"],
            bundleIdentifier: "com.techshorts.studio",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .camera),
            accentColor: .presetColor(.cyan),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .landscapeRight,
                .landscapeLeft,
                .portrait
            ],
            capabilities: [
                .camera(purposeString: "TechShorts Studio uses the iPad camera to record your face at 60fps."),
                .microphone(purposeString: "TechShorts Studio uses your external or built-in microphone to record audio."),
                .speechRecognition(purposeString: "TechShorts Studio transcribes your speech on-device to generate editable captions."),
                .photoLibraryAdd(purposeString: "TechShorts Studio saves your exported YouTube Shorts directly to Photos."),
                .localNetwork(purposeString: "TechShorts Studio hosts a local Wi-Fi remote so your phone can advance topics while filming.")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "Sources"
        )
    ]
)
