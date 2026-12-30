// Generic OpenAI-compatible adapter. The provider supplies the endpoint, an
// optional API key, and an explicit model list; both OpenAI wire dialects are
// available.
package harness

// OpenAI-compatible providers have no built-in endpoint: the config must name
// one, and there is no legacy fallback.
