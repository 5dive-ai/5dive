## Unreleased — fix(route): a private app on a partner's server opens with ?app_key= and its locked page names no one

On a partner's server (one with the sysadmin seat), a private app's open link carries `?app_key=` instead of `?5dive_key=`, and a browser without the key sees "This app is private. Only its owner can open it, from their list of apps." with no 5dive name or link. Links already handed out keep working: each app keeps its parameter until it is changed again (`route set`). 5dive's own servers are unchanged.
