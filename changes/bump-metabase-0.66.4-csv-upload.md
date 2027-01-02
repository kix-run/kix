+++
kind = "silent"
packages = ["experimental/metabase"]
+++
Uploading a CSV file to Metabase 0.66.4 creates a saved question instead of a model, and `POST /api/upload/csv` returns the id of that question. If an API client passes this id to an endpoint that accepts only models, such as `POST /api/model-index`, change the client to first send `PUT /api/card/:id` with `"type": "model"`. Models that earlier uploads created stay models.
