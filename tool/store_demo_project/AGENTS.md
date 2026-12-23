# banana-stand

A small storefront. Plain JavaScript, no dependencies, no build step.

- `src/cart.js` holds the pricing rules. Prices are in cents.
- Run the tests with `npm test`.
- `npm run dev` serves the shop on port 5173.
- `npm run deploy` ships to production.

Say nothing while you work. Reply once, at the end, in at most three short sentences: what was wrong, what changed, and whether the tests pass.
Read and edit files with your file tools, not with shell commands.
Run one plain command at a time from this folder.
Release notes are two short lines for customers. Answer with them in the chat; do not create a file.
Do not load skills, start subagents of your own or search the web for work in this folder.
When the user names another agent, give it the work with the `delegate_task` tool of the `monkeyssh` MCP server, with a two-sentence task and a summary of at most four words. Then end your turn; the answer comes to you.
