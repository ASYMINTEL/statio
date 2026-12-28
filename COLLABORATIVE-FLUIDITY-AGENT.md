# Author

*Early draft. For the agent writing a change; the other side is
[COLLABORATIVE-FLUIDITY-HUMAN.md](COLLABORATIVE-FLUIDITY-HUMAN.md).*

Proof = Outcome, Agent, Scope, Layers, Command, Exit, Reviewed, Pending

Before editing, say what the person running the box will see change, and name the
files you expect to touch (see the layout in `AGENTS.md`). Find the existing
function before adding one. Make the smallest change and leave unrelated lines alone.

Run `tests/run.sh`, and show the case that fails without your change. Anything that
changes a system setting also needs uninstall to put it back, with a test.
Record each proof field with real output. Tests here use stubs, so list live
behavior under Pending. Never write a review for someone else. If the change needs
the tests or the scan weakened, stop and ask.
