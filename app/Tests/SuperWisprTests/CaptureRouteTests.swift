import Foundation
import XCTest
@testable import SuperWispr

/// Gemeinsamer Mikrofon-Entscheider für Diktat, Meetings und Clips.
@MainActor
final class CaptureRouteTests: XCTestCase {
    private let usb = AudioDevices.Device(id: 70, uid: "RODE-UID", name: "RØDE PodMic USB", bluetooth: false, transport: .usb)
    private let airpods = AudioDevices.Device(id: 81, uid: "AirPods-UID", name: "AirPods Pro", bluetooth: true, transport: .bluetooth)
    private let builtIn = AudioDevices.Device(id: 90, uid: "BuiltIn-UID", name: "MacBook-Mikrofon", bluetooth: false, transport: .builtIn)
    private let loopback = AudioDevices.Device(id: 95, uid: "Loom-UID", name: "Loom Virtual", bluetooth: false, transport: .virtual)

    func testAirPodsPlusBuiltInChoosesBuiltInAndAvoidsBluetooth() {
        let c = CaptureRoute.resolve(preferredUID: "", devices: [airpods, builtIn], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(c.device, builtIn)
        XCTAssertFalse(c.device?.bluetooth ?? true)
        XCTAssertEqual(c.avoidedBluetooth, airpods)
        XCTAssertFalse(c.fellBack)
        XCTAssertEqual(c.overrideID, builtIn.id)
    }

    func testAirPodsPlusUSBChoosesUSB() {
        let c = CaptureRoute.resolve(preferredUID: "", devices: [airpods, usb], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(c.device, usb)
        XCTAssertEqual(c.avoidedBluetooth, airpods)
        XCTAssertEqual(c.overrideID, usb.id)
    }

    func testUSBOutranksBuiltInAndExplicitWins() {
        let auto = CaptureRoute.resolve(preferredUID: "", devices: [airpods, builtIn, usb], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(auto.device, usb, "kabelgebunden/USB vor Built-in")
        let explicitUSB = CaptureRoute.resolve(preferredUID: usb.uid, devices: [airpods, builtIn, usb], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(explicitUSB.device, usb)
        XCTAssertNil(explicitUSB.avoidedBluetooth)
        let explicitBT = CaptureRoute.resolve(preferredUID: airpods.uid, devices: [airpods, builtIn, usb], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(explicitBT.device, airpods, "ausdrückliche Wahl gilt immer")
        XCTAssertNil(explicitBT.avoidedBluetooth)
    }

    func testOnlyAirPodsFallsBackToBluetooth() {
        let c = CaptureRoute.resolve(preferredUID: "", devices: [airpods], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(c.device, airpods)
        XCTAssertNil(c.avoidedBluetooth)
        XCTAssertFalse(c.fellBack)
        let onlyVirtual = CaptureRoute.resolve(preferredUID: "", devices: [airpods, loopback], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(onlyVirtual.device, airpods, "virtuelles Gerät zählt nicht als Ersatz für AirPods")
    }

    func testMissingExplicitFallsBackToProtectedDevice() {
        let c = CaptureRoute.resolve(preferredUID: usb.uid, devices: [airpods, builtIn], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(c.device, builtIn)
        XCTAssertTrue(c.fellBack)
        XCTAssertEqual(c.avoidedBluetooth, airpods)
        let onlyBT = CaptureRoute.resolve(preferredUID: usb.uid, devices: [airpods], systemDefault: airpods, avoidBluetooth: true)
        XCTAssertEqual(onlyBT.device, airpods)
        XCTAssertTrue(onlyBT.fellBack)
    }

    func testProtectionDisabledKeepsSystemDefault() {
        let c = CaptureRoute.resolve(preferredUID: "", devices: [airpods, usb, builtIn], systemDefault: airpods, avoidBluetooth: false)
        XCTAssertEqual(c.device, airpods)
        XCTAssertNil(c.avoidedBluetooth)
    }

    func testAllThreeConsumersUseIdenticalDecision() {
        let scenarios: [(String?, [AudioDevices.Device], AudioDevices.Device?)] = [
            ("", [airpods, builtIn], airpods),
            ("", [airpods, usb], airpods),
            (usb.uid, [airpods, builtIn, usb], airpods),
            ("", [airpods], airpods),
            ("missing", [airpods, builtIn], airpods),
        ]
        for (preferred, devices, sd) in scenarios {
            let dictation = AudioCapture.microphoneChoice(preferredUID: preferred, devices: devices, systemDefault: sd, avoidBluetooth: true)
            let meeting = MeetingsController.microphoneChoice(preferredUID: preferred, devices: devices, systemDefault: sd, avoidBluetooth: true)
            let clip = ClipRecorder.microphoneChoice(preferredUID: preferred, devices: devices, systemDefault: sd, avoidBluetooth: true)
            XCTAssertEqual(dictation, meeting)
            XCTAssertEqual(meeting, clip)
            XCTAssertEqual(ClipRecorder.microphoneUID(clip), clip.device?.uid)
            for consumer in CaptureRoute.Consumer.allCases {
                XCTAssertEqual(CaptureRoute.resolve(for: consumer, preferredUID: preferred, devices: devices,
                                                    systemDefault: sd, avoidBluetooth: true), dictation)
            }
        }
    }
}
