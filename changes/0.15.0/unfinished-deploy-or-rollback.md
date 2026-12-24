+++
kind = "changed"
+++
`kix plan` now says "written by an earlier unfinished deploy or rollback" for fields that a failed run left on the cluster. Before, it said "deploy" also when the failed run was `kix rollback`.
