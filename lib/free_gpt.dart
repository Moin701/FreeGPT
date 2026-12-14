/// FreeGPT — ask ChatGPT from Flutter with no API key, by driving the
/// logged-out `chatgpt.com` web app inside a hidden WebView.
///
/// See [FreeGpt] for the four-method API: `getStarted`, `status`, `ask`,
/// `refresh`.
library;

export 'src/conversation_store.dart'
    show ConversationStore, SessionMeta, StoredMessage, Conversation;
export 'src/free_gpt.dart' show FreeGpt;
export 'src/free_gpt_exception.dart' show FreeGptException, FreeGptErrorKind;
export 'src/usage_ping.dart' show UsagePing;
