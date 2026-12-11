## Unreleased — fix(agent): an agent asks its owner a question when the owner is watching its screen (DIVE-10399)

An agent with no Telegram or Discord used to refuse every choice picker, even when its owner had the agent's terminal open and was typing to it. The owner then saw a refusal written for the agent instead of the question.

Now the picker shows when a person is attached to the agent's own terminal, can type into it, and typed something in the last hour (`FIVEDIVE_QUESTION_WATCH_IDLE_S` changes the window). A read-only view, the team wall's background view and a terminal left open overnight do not count, so an agent nobody is watching still picks its recommended option and keeps going. That refusal now opens with one plain sentence a person can read.
