## Unreleased — fix(agents): an agent that acts on its own repairs a key it broke without asking (DIVE-11268)

An agent on this setting used to ask its owner before touching any key, even to put back one it had just broken itself. Now it restores the same key or access, for the same holder, and says so afterwards. Creating new access, or widening it, still needs the owner's yes.
