import Foundation
import Testing
@testable import CopierCore

@Suite("TransferPlanner")
struct TransferPlannerTests {
    let destination = URL(fileURLWithPath: "/Volumes/SSD/Photos")

    private func file(_ name: String, day: String, camera: String? = nil, size: Int64 = 10) -> MediaFile {
        MediaFile(
            name: name,
            url: URL(fileURLWithPath: "/card/\(name)"),
            relativePath: name,
            size: size,
            captureDate: DateParsing.parseFlexible("\(day) 12:00:00"),
            camera: camera,
            isMedia: true
        )
    }

    let dayOne = Day(year: 2026, month: 9, day: 17)
    let dayTwo = Day(year: 2026, month: 9, day: 18)

    @Test("a group with its own destination creates its new folder there")
    func destinationPerGroup() {
        let file = MediaFile(name: "a.jpg", url: URL(fileURLWithPath: "/card/a.jpg"), relativePath: "a.jpg", size: 1, isMedia: true)
        let plan = TransferPlanner.plan(
            groups: [
                PlanGroup(day: nil, target: .named("Trip"), files: [file], destination: URL(fileURLWithPath: "/nas")),
                PlanGroup(day: nil, target: .named("Trip"), files: [file]),
            ],
            destination: URL(fileURLWithPath: "/desktop")
        )
        #expect(plan.folders.map(\.url.path) == ["/nas/Trip", "/desktop/Trip"])
    }

    @Test("folder per day, new folders")
    func folderPerDayNew() {
        let files = [file("a.jpg", day: "2026-09-17"), file("b.jpg", day: "2026-09-18")]
        let plan = TransferPlanner.plan(
            files: files,
            targets: [dayOne: .new(title: "Trip"), dayTwo: .new(title: "")],
            destination: destination
        )
        #expect(plan.folders.map(\.url.lastPathComponent) == ["2026.09.17 - Trip", "2026.09.18"])
        #expect(plan.folders.filter(\.isNew).count == plan.folders.count)
        #expect(plan.jobs.map(\.destinationFolder.path) == [
            "/Volumes/SSD/Photos/2026.09.17 - Trip",
            "/Volumes/SSD/Photos/2026.09.18",
        ])
        #expect(plan.totalBytes == 20)
    }

    @Test("folder per day honours a custom date format")
    func customFormat() {
        let plan = TransferPlanner.plan(
            files: [file("a.jpg", day: "2026-09-17")],
            targets: [dayOne: .new(title: "Trip")],
            destination: destination,
            dateFormat: "YY-MM-DD"
        )
        #expect(plan.folders[0].url.lastPathComponent == "26-09-17 - Trip")
    }

    @Test("existing folder target is used verbatim")
    func existingTarget() {
        let existing = URL(fileURLWithPath: "/Volumes/SSD/Photos/2026.09.17 - Old trip")
        let plan = TransferPlanner.plan(
            files: [file("a.jpg", day: "2026-09-17")],
            targets: [dayOne: .existing(existing)],
            destination: destination
        )
        #expect(plan.folders[0].url == existing)
        #expect(plan.folders[0].isNew == false)
        #expect(plan.jobs[0].destinationFolder == existing)
    }

    @Test("camera subfolders nest inside the day folder")
    func cameraSubfolders() {
        let files = [
            file("a.jpg", day: "2026-09-17", camera: "Canon EOS R5"),
            file("b.mp4", day: "2026-09-17", camera: "DJI Mavic 3 Pro"),
            file("c.jpg", day: "2026-09-17"),
        ]
        let plan = TransferPlanner.plan(
            files: files,
            targets: [dayOne: .new(title: "Trip")],
            destination: destination,
            cameraSubfolders: true
        )
        #expect(plan.folders.map(\.url.lastPathComponent) == ["2026.09.17 - Trip"])
        #expect(Set(plan.jobs.map(\.destinationFolder.path)) == [
            "/Volumes/SSD/Photos/2026.09.17 - Trip/Canon EOS R5",
            "/Volumes/SSD/Photos/2026.09.17 - Trip/DJI Mavic 3 Pro",
            "/Volumes/SSD/Photos/2026.09.17 - Trip/Unknown",
        ])
    }

    @Test("groups of one day get their own folders, equal names share one, empty groups are dropped")
    func groups() {
        let plan = TransferPlanner.plan(
            groups: [
                PlanGroup(day: dayOne, target: .new(title: "Wedding"), files: [file("a.jpg", day: "2026-09-17")]),
                PlanGroup(day: dayOne, target: .new(title: "Brunch"), files: [file("b.jpg", day: "2026-09-17")]),
                PlanGroup(day: dayOne, target: .new(title: "Wedding"), files: [file("c.jpg", day: "2026-09-17")]),
                PlanGroup(day: dayTwo, target: .new(title: ""), files: []),
            ],
            destination: destination
        )
        #expect(plan.folders.map(\.url.lastPathComponent) == ["2026.09.17 - Wedding", "2026.09.17 - Brunch"])
        #expect(plan.folders[0].files.map(\.name) == ["a.jpg", "c.jpg"])
        #expect(plan.fileCount == 3)
    }

    @Test("no files means no jobs")
    func empty() {
        let plan = TransferPlanner.plan(files: [], targets: [:], destination: destination)
        #expect(plan.jobs.isEmpty)
        #expect(plan.folders.isEmpty)
    }
}
