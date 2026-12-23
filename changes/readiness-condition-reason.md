+++
kind = "fixed"
+++
`kix deploy` now finds a failure that an operator reports as one of several conditions of the same type. Before, it read only the first condition of each type. When an operator wrote two `Warning` conditions, and the second one said that it had refused a change, the deploy reported success.
