+++
kind = "security"
packages = ["experimental/metabase"]
+++
`metabase` runs Metabase 0.66.4 instead of 0.66.3. Metabase now checks a user's permissions for everything a query reads when the query starts from a saved question or model. Before, Metabase could ask only for access to the collection of that question or model, even when the query also read other tables or contained SQL. A user who relied on this now gets a permission error, so if the user should see that data, give their group the data permissions the query needs. Keyword search is also faster for users who are not administrators, and Metabot offers more models. The first deploy after the upgrade stops the running pods and then starts new ones, so Metabase is unavailable until they are ready.
