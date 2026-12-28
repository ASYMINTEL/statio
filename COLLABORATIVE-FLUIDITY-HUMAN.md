# Reviewer

*Early draft. For the person directing the agent or reviewing its change; the other side is
[COLLABORATIVE-FLUIDITY-AGENT.md](COLLABORATIVE-FLUIDITY-AGENT.md).*

Proof = Outcome, Agent, Scope, Layers, Command, Exit, Reviewed, Pending

Tell the agent what the machine should do afterwards and which parts it may change.
Ask it to show where that behavior lives now.

Run `tests/run.sh` yourself. Read `statio install --root <dir> --dry-run`: is every
line something you want on your machine, and can uninstall undo it? Compare the
changed files with the promise. If a test was edited to make it pass, ask for a
separate explanation. Anything only proven with stubs stays Pending until someone
has seen it on a real box.
