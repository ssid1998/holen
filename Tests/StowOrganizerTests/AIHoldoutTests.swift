import Foundation
import XCTest
@testable import StowOrganizer

final class AIHoldoutTests: XCTestCase {
    func testIndependentSyntheticHoldout() async throws {
        guard ProcessInfo.processInfo.environment["STOW_LIVE_AI_HOLDOUT"] == "1" else { throw XCTSkip("Live holdout is opt-in") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StowAIHoldout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Separately authored examples, not used to tune the prompt or the first 200-file set.
        let examples: [(String, String, String)] = [
            ("subscription-renewal", "Subtotal 24.00. VAT 4.80. Amount due 28.80.", "Invoices"),
            ("parking-charge", "Transaction completed. Total 7.50. Merchant city parking.", "Invoices"),
            ("order-summary", "Order number 372. Card charged. Total paid 48.00.", "Invoices"),
            ("utility-statement", "Account charges this month. Pay before the due date.", "Invoices"),
            ("travel-expense", "Fare 120.00. Payment received. Booking confirmation.", "Invoices"),
            ("shop-purchase", "Items: milk, bread. Total paid 5.20.", "Invoices"),
            ("membership-fee", "Your payment of 25.00 has been processed.", "Invoices"),
            ("supplier-charge", "Balance due 599. Payment terms 30 days.", "Invoices"),
            ("IMG_0042", "A digital picture of mountains at sunset.", "Images"),
            ("DSC_8130", "A photograph from a birthday gathering.", "Images"),
            ("avatar-export", "A small square portrait for a profile.", "Images"),
            ("banner-art", "A wide illustration for a web page header.", "Images"),
            ("camera-roll-7", "A picture captured during a walk.", "Images"),
            ("logo-final", "An image of a brand mark.", "Images"),
            ("map-drawing", "A scanned drawing showing streets and buildings.", "Images"),
            ("landscape-export", "A digital picture of a lake.", "Images"),
            ("methodology", "Participants were assigned to two groups and results were compared.", "Research"),
            ("experiment-notes", "Hypothesis, sample size, observations and confidence intervals.", "Research"),
            ("survey-analysis", "We examined responses from 500 participants.", "Research"),
            ("working-paper-draft", "Abstract: this study evaluates a new estimation method.", "Research"),
            ("systematic-review", "We reviewed published evidence across several databases.", "Research"),
            ("dataset-findings", "Methods, results, discussion and limitations.", "Research"),
            ("lab-results", "Experimental measurements and statistical significance.", "Research"),
            ("university-thesis", "A graduate dissertation on risk modelling.", "Research"),
            ("parse_records", "def parse_records(rows): return [r.strip() for r in rows]", "Code"),
            ("fetch_data", "import requests\nresponse = requests.get(url)", "Code"),
            ("render_view", "function renderView(items) { return items.map(x => x.name); }", "Code"),
            ("worker_loop", "while running: process_next_job()", "Code"),
            ("settings_config", "const config = { enabled: true }; export default config;", "Code"),
            ("build_task", "#!/bin/sh\necho building", "Code"),
            ("transform_rows", "SELECT name, total FROM invoices WHERE total > 10;", "Code"),
            ("client_module", "class Client: pass", "Code"),
            ("team-sync", "Attendees, topics discussed, decisions and action items.", "Documents"),
            ("trip-itinerary", "Monday: train departure. Tuesday: visit the museum.", "Documents"),
            ("project-brief", "Objective, scope, stakeholders and milestones.", "Documents"),
            ("cover-letter", "Dear hiring team, I am writing to apply for the role.", "Documents"),
            ("weekly-planning", "Priorities, deadlines, dependencies and next steps.", "Documents"),
            ("policy-update", "The following procedures apply to employees.", "Documents"),
            ("presentation-outline", "Introduction, background, key points and conclusion.", "Documents"),
            ("meeting-agenda", "Welcome, updates, discussion, closing.", "Documents")
        ]
        let model = ProcessInfo.processInfo.environment["STOW_EVAL_MODEL"] ?? "apple"
        let engine: any AIClassificationEngine = model == "apple" ? AppleClassificationEngine() : OllamaClassificationEngine(model: model)
        let folders = ["Code", "Documents", "Images", "Invoices", "Research"]
        var correct = 0
        var missing = 0
        let start = Date()
        for (index, item) in examples.enumerated() {
            let url = root.appendingPathComponent("\(item.0).txt")
            try Data(item.1.utf8).write(to: url)
            let generic = ClassificationMatch(destinationFolder: "Documents", reason: "Extension", source: .fileExtension("txt"))
            let classifier = Layer2Classifier(engine: engine)
            let result = await classifier.classify(fileURL: url, metadata: nil, layer1: generic, folders: folders)
            if result?.destinationFolder == item.2 { correct += 1 }
            if result == nil { missing += 1 }
            if (index + 1).isMultiple(of: 10) { FileHandle.standardOutput.write(Data("Holdout: \(index + 1)/40\n".utf8)) }
        }
        FileHandle.standardOutput.write(Data("Independent synthetic holdout \(model): \(correct)/40; no answer \(missing); seconds \(Date().timeIntervalSince(start))\n".utf8))
        XCTAssertEqual(examples.count, 40)
    }
}
