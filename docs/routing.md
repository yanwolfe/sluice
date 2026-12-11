# How an account is picked

Within a profile's pool:

- **Soonest lost first.** A request goes to the unspent account whose remaining allowance is lost
  soonest: at its longest window's reset, or sooner where a reset it holds lapses first, since that
  reset gives back what is used before then. An account with no usage yet goes last, so an idle
  window is not started early.
- **A model's own share.** A request for a model that has its own share of the week passes over an
  account that has spent that share; the account still answers for other models.
- **A model the plan lacks.** An account whose plan does not include the model asked for says so once,
  and is then passed over for that model until it is signed in again, its plan changes or Sluice
  restarts; it still answers for other models. Where every account that has the model is spent, the
  client hears that, and not that the model is to be paid for.
- **Stay warm.** A conversation stays on the account that last served it for as long as its prompt
  cache lives there (an hour for Claude Code, assumed half an hour for Codex). After that it is
  placed afresh. A cache is one model's own, so each model a conversation asks for, its subagents'
  too, is held apart: one moving to another account does not take the others with it.
- **Keep going.** When an account refuses because an allowance is spent, the request is resent on
  the next account before the client sees anything. When the last one refuses too, each is asked
  how it stands now, and one that is back after all gets the request. A plain rate limit is passed
  through.
- **Pass over what cannot serve.** An account the provider says it will not serve at all, because
  its subscription has lapsed or its sign-in is gone, is passed over the same way and shown with the
  reason. It is sent no more requests until it answers again (when the panel opens, when the rest of
  the pool is out, or when it is signed in again), unless the whole pool is in that state. A `401`
  to a request may be about the request, so it moves the request on, and only the account's own
  usage answering `401` too marks it signed out.
- **Resets, with the bolt on.** A reset is used when it gives the most back. When every account of
  the pool has refused a request, one that refills everything an account has spent is used and the
  request is answered by that account: the one that refills the fewest limits, so that a wider one
  is kept, unless a wider one lapses before those limits come back. A reset that refills a week is
  not spent to skip a five-hour wait. With no request waiting, a reset is used when its account has
  spent a limit and the reset lapses before that limit comes back, and in its last six hours on
  whatever it refills that is used at all. A reset is only used on an account that has just said
  how it stands. Where a use's outcome is not known, or it did not bring the account back, no more
  are used on that account by Sluice until you use one there yourself or Sluice restarts.

Claude tells of resets to Claude Code alone, so Sluice asks for them under the name and version
Claude Code itself last came through with, and until it has come through none are shown.

## How a pool is counted

A pool's share is each account's week, counted by the account's size: what a point of its week is
seen to hold, learned from what the account answered with between one rise of its week and the next.
Until ten rises were seen, it is what the account's plan is taken to hold. A token of each kind is
weighed by a formula fitted with `script/fit.py` and shipped. What a model's tokens weigh beside
another's is learned, from the last 120 rises of all of a provider's accounts together, so a new model
needs no word from Sluice; until it was behind 20 points of rises, it weighs as the heaviest that was.
Weights only say how models compare, so the sizes are held to the plans': in the middle, an account is
as big as its plan is taken to be. `sluice status` says how far each account's size varies. A provider
without a formula has its accounts sized by their plans' multiples.
