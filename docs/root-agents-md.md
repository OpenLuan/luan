# Root AGENTS.md instructions

Each site workspace has a root-level `AGENTS.md` file. When a site-agent system prompt is built, Luan reads only that file; nested `AGENTS.md` files are not discovered automatically.

If the file does not exist, Luan creates an empty `AGENTS.md` at the site workspace root. Empty or whitespace-only files are ignored. Non-empty content is appended to the site-agent system prompt under a clearly labeled repository-instructions section.

If the root file references, links to, or directs the agent to another `AGENTS.md` or repository instruction file, the agent must use `read_file` to read that file before proceeding. It must not claim to have read or follow content that it has not actually loaded.

The injected content is sanitized as UTF-8 and limited to 65536 bytes. Additional repository guidance should be linked from the root file rather than relying on recursive discovery.
