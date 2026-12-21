// The shape of the one door. Other namespaces reach Discord through this
// interface, so they never name `ns_discord` and their tests need no socket.
// Outside tests only `discord.Client` implements it, and `main` wraps that.
//
// Nothing here throws. A failed call reports a Diagnostic and returns the
// plain fact of what happened, so no error text can travel back to a caller
// that might hand it to the model.

interface Door {
    /// Sends a reply. Returns the messages Discord created, several when the
    /// text was chunked, none when the send failed.
    function post(self, reply: PersonaReply) -> Message[] throws never;

    /// Returns whether the reaction was added.
    function react(self, channel_id: string, message_id: string, emoji: string) -> bool
        throws never;

    /// One page of channel history, newest first, older than `before`. An
    /// empty page is the start of the channel; null is a failed request.
    function history(self, channel_id: string, before: string?, limit: int) -> Message[]?
        throws never;
}
