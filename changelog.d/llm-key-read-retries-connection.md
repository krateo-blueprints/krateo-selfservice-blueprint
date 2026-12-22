### Fixed

- **The llm-key upgrade kind test no longer reports a connection timeout as a different key.** The helper that reads a consumer's key through the child retries on a connection error for up to 60 seconds, printing each attempt, and fails with "could not read" if it never connects; a key that is read and differs still fails at once, and so does any other error.
