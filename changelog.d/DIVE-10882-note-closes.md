## Unreleased — fix(ci): the daily model check closes its own note once every pin in it is current (DIVE-10882)

Repo upkeep only, nothing changes on your server. The check kept one issue listing model pins for a person to weigh, but it only ever edited that issue. After the pins were moved the issue stayed open and still named the old ones.
