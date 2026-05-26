// ContactsTool.swift — Read-only Contacts access (Tier 2 §2.2 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools backed by the Contacts framework. ALL three are
// .confirm — Contacts is sensitive PII and must never run silently.
//
// v1 is intentionally read-only (search / get / lookup-by-email).
// `contacts_create` / `contacts_update` / `contacts_delete` are deliberately
// NOT in this version per the plan's privacy notes.
//
// Export redaction: results from every `contacts_*` tool are scrubbed from
// conversation exports by `ConversationExporter.scrubSensitiveContent`
// (see the matching branch there).

import Foundation
import Contacts

@MainActor
final class ContactsTool: AgentToolProvider {
    let appID = "agent_contacts"
    let providedToolNames = [
        "contacts_search",
        "contacts_get",
        "contacts_by_email"
    ]
    let toolVersion = "1.0.0"

    /// Shared store. CNContactStore is thread-safe for reads.
    private let store = CNContactStore()

    /// Access-state cache (tri-state). Mirrors RemindersTool's pattern.
    private var accessGranted: Bool? = nil

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "contacts_search",
                   description: "Search the user's Contacts by name. Returns matching contacts as concise summaries (name, primary email, primary phone).",
                   schema: h.schema(properties: [
                       "query": h.stringProp("Name or partial name to search for (case-insensitive).")
                   ], required: ["query"]), format: format),
            h.tool(name: "contacts_get",
                   description: "Fetch a single contact by identifier. Returns the full name, all emails, all phone numbers, postal addresses, and organization.",
                   schema: h.schema(properties: [
                       "identifier": h.stringProp("Contacts identifier returned by contacts_search or contacts_by_email.")
                   ], required: ["identifier"]), format: format),
            h.tool(name: "contacts_by_email",
                   description: "Find the contact associated with an email address. Returns the identifier and display name, or an empty result if not found.",
                   schema: h.schema(properties: [
                       "email": h.stringProp("Email address to look up (exact match, case-insensitive).")
                   ], required: ["email"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // All three tools are read-only, but they're PII-sensitive so
        // `.isReadOnly = true` is consistent with their semantics.
        true
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "contacts_search":
            return "Search contacts: \(call.arguments["query"]?.stringValue ?? "")"
        case "contacts_get":
            return "Read contact: \(call.arguments["identifier"]?.stringValue ?? "")"
        case "contacts_by_email":
            return "Lookup contact by email: \(call.arguments["email"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard await ensureAccess() else {
            return .failure(.permanent(
                "Contacts access was denied. Grant it in System Settings > Privacy & Security > Contacts."
            ), metadata: metadata())
        }

        switch input.toolName {
        case "contacts_search":     return executeSearch(input, metadata: metadata)
        case "contacts_get":        return executeGet(input, metadata: metadata)
        case "contacts_by_email":   return executeByEmail(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown contacts tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Access

    private func ensureAccess() async -> Bool {
        if let cached = accessGranted { return cached }

        let status = CNContactStore.authorizationStatus(for: .contacts)
        switch status {
        case .authorized:
            accessGranted = true
            return true
        case .denied, .restricted:
            accessGranted = false
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                store.requestAccess(for: .contacts) { [weak self] granted, _ in
                    Task { @MainActor in
                        self?.accessGranted = granted
                        continuation.resume(returning: granted)
                    }
                }
            }
        case .limited:
            // macOS 14+ Limited access — treat as granted for fetch calls.
            accessGranted = true
            return true
        @unknown default:
            accessGranted = false
            return false
        }
    }

    // MARK: - Tool impls

    private func executeSearch(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let qRaw = input.parameters["query"]?.stringValue ?? ""
        let q = qRaw.trimmedBiscuitsValue
        guard !q.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'query'"), metadata: metadata())
        }
        let predicate = CNContact.predicateForContacts(matchingName: q)
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey,
            CNContactGivenNameKey,
            CNContactFamilyNameKey,
            CNContactOrganizationNameKey,
            CNContactEmailAddressesKey,
            CNContactPhoneNumbersKey
        ].map { $0 as CNKeyDescriptor }
        do {
            let matches = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
            if matches.isEmpty {
                return .success(.text("No contacts match '\(q)'."), metadata: metadata())
            }
            let lines = matches.prefix(50).map { Self.summarize($0) }
            var text = lines.joined(separator: "\n")
            if matches.count > 50 {
                text += "\n… \(matches.count - 50) additional match(es) not shown."
            }
            return .success(.text(text), metadata: metadata())
        } catch {
            return .failure(.transient("Contacts search failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeGet(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let id = input.parameters["identifier"]?.stringValue,
              Self.isValidIdentifier(id) else {
            return .failure(.permanent("Missing or invalid 'identifier'"), metadata: metadata())
        }
        // BUG FIX: removed CNContactNoteKey. On macOS 14+ reading that
        // property requires the `com.apple.developer.contacts.notes`
        // entitlement; without it CNContactStore throws at fetch time with
        // a generic error, breaking the tool entirely. Notes are sensitive
        // anyway, so omitting them matches the spec's read-only privacy
        // posture.
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey,
            CNContactGivenNameKey,
            CNContactFamilyNameKey,
            CNContactMiddleNameKey,
            CNContactNicknameKey,
            CNContactOrganizationNameKey,
            CNContactJobTitleKey,
            CNContactEmailAddressesKey,
            CNContactPhoneNumbersKey,
            CNContactPostalAddressesKey,
            CNContactUrlAddressesKey,
            CNContactBirthdayKey
        ].map { $0 as CNKeyDescriptor }
        do {
            let contact = try store.unifiedContact(withIdentifier: id, keysToFetch: keys)
            return .success(.text(Self.describe(contact)), metadata: metadata())
        } catch {
            return .failure(.notFound("Contact not found: \(id)"), metadata: metadata())
        }
    }

    private func executeByEmail(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let rawEmail = (input.parameters["email"]?.stringValue ?? "").trimmedBiscuitsValue
        guard !rawEmail.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'email'"), metadata: metadata())
        }
        let email = rawEmail.lowercased()
        // Validate email shape loosely (reject obvious garbage).
        guard email.contains("@"), !email.contains(" ") else {
            return .failure(.permanent("Invalid email syntax"), metadata: metadata())
        }
        let predicate = CNContact.predicateForContacts(matchingEmailAddress: email)
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey,
            CNContactGivenNameKey,
            CNContactFamilyNameKey,
            CNContactOrganizationNameKey
        ].map { $0 as CNKeyDescriptor }
        do {
            let matches = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
            if matches.isEmpty {
                return .success(.text("No contact with email \(email)."), metadata: metadata())
            }
            let lines = matches.prefix(10).map { c -> String in
                let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                let label = name.isEmpty ? c.organizationName : name
                return "- [\(c.identifier)] \(label.isEmpty ? "(unknown)" : label)"
            }
            return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
        } catch {
            return .failure(.transient("Contacts lookup failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - Helpers

    static func isValidIdentifier(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard (1...128).contains(trimmed.count) else { return false }
        // Contacts identifiers are UUIDs with optional prefixes. Accept
        // URL-safe alphanumerics + hyphen/colon.
        // BUG FIX: reject leading '-' / ':' so a crafted identifier can't
        // be interpreted as a flag when eventually used downstream.
        if trimmed.hasPrefix("-") || trimmed.hasPrefix(":") { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-:_")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func summarize(_ c: CNContact) -> String {
        let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        var parts = ["- [\(c.identifier)] \(name.isEmpty ? c.organizationName : name)"]
        if let firstEmail = c.emailAddresses.first {
            parts.append("    email: \(firstEmail.value as String)")
        }
        if let firstPhone = c.phoneNumbers.first {
            parts.append("    phone: \(firstPhone.value.stringValue)")
        }
        if !c.organizationName.isEmpty && !name.isEmpty {
            parts.append("    org: \(c.organizationName)")
        }
        return parts.joined(separator: "\n")
    }

    private static func describe(_ c: CNContact) -> String {
        var parts: [String] = []
        let name = [c.givenName, c.middleName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        parts.append("ID: \(c.identifier)")
        if !name.isEmpty { parts.append("Name: \(name)") }
        if !c.nickname.isEmpty { parts.append("Nickname: \(c.nickname)") }
        if !c.organizationName.isEmpty { parts.append("Organization: \(c.organizationName)") }
        if !c.jobTitle.isEmpty { parts.append("Title: \(c.jobTitle)") }
        if !c.emailAddresses.isEmpty {
            parts.append("Emails:")
            for e in c.emailAddresses {
                parts.append("  - \(e.label ?? "") \(e.value as String)".trimmingCharacters(in: .whitespaces))
            }
        }
        if !c.phoneNumbers.isEmpty {
            parts.append("Phones:")
            for p in c.phoneNumbers {
                parts.append("  - \(p.label ?? "") \(p.value.stringValue)".trimmingCharacters(in: .whitespaces))
            }
        }
        if !c.postalAddresses.isEmpty {
            parts.append("Addresses:")
            for a in c.postalAddresses {
                let formatted = CNPostalAddressFormatter.string(from: a.value, style: .mailingAddress)
                parts.append("  - \(formatted.replacingOccurrences(of: "\n", with: ", "))")
            }
        }
        if !c.urlAddresses.isEmpty {
            parts.append("URLs:")
            for u in c.urlAddresses {
                parts.append("  - \(u.value as String)")
            }
        }
        // BUG FIX: note access removed — the CNContactNoteKey fetch key is
        // gated behind the `com.apple.developer.contacts.notes` entitlement
        // on macOS 14+. Accessing `c.note` without that entitlement would
        // throw CNPropertyNotFetchedException at read time.
        return parts.joined(separator: "\n")
    }
}
