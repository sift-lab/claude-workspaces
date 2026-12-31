import Foundation

/// Keeps the name a conversation has inside Claude Code (what `/resume` lists) equal to the app's title.
///
/// The hooks SessionStart and UserPromptSubmit carry the current name (`session_title`) and may answer
/// with a new one (`sessionTitle`, the same as `/rename`). A name the person gave with `/rename` wins.
public enum ConversationTitle {
    public enum Step: Equatable, Sendable {
        case keep
        /// Name the conversation.
        case send(String)
        /// The person named it inside Claude Code: the app takes that name.
        case adopt(String)
    }

    /// - current: the name Claude Code says the conversation has.
    /// - sent: the last name the app gave it, or took from it.
    /// - generic: the start of the names older versions passed with `--name` ("project branch").
    public static func step(title: SessionTitle?, current: String?, sent: String?, generic: String) -> Step {
        let current = current.flatMap { $0.isEmpty ? nil : $0 }
        if let title, title.full == current { return .keep }
        if let current, current != sent {
            // Before the first name from this version, the app's own title is the better one.
            let old = sent == nil && (title != nil || current.hasPrefix(generic + " "))
            if !old { return .adopt(current) }
        }
        guard let title else { return .keep }
        // No name reported although this one was sent: that Claude Code does not report it here.
        if current == nil, sent == title.full { return .keep }
        return .send(title.full)
    }

    /// What the hook prints to name the conversation.
    public static func reply(event: String, name: String) -> String {
        var line = JSONValue.object(["hookSpecificOutput": .object([
            "hookEventName": .string(event), "sessionTitle": .string(name),
        ])]).encodedLine()
        line.removeLast()
        return String(decoding: line, as: UTF8.self)
    }
}
