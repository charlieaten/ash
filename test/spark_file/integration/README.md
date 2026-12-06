# Tastebuds Comment Like parity on PostgreSQL

Run this check from an Ash checkout with Mix dependencies installed, PostgreSQL
16 or later on `PATH` through `pg_config`, and a Tastebuds checkout with its test
dependencies compiled. The script loads AshPostgres and its dependencies from
the Tastebuds build directory and uses Ash from the current checkout. Set
`TASTEBUDS_BUILD_PATH` if the Tastebuds build lives outside `_build/test`.

```sh
sh test/spark_file/integration/check_tastebuds_comment_like.sh /path/to/tastebuds
```

The script starts PostgreSQL on a private temporary Unix socket and cleans up
when it exits. It reads the native Comment Like resource from Tastebuds and
redirects it to the test domain, repo, and table. Both resource versions use the
same simplified related resources and signal contract.

The assertions cover PostgreSQL table and reference metadata, composite primary
keys, create and read policies, relationship loading, duplicate likes, destroy
policies after membership changes, foreign-key cascades, and the values sent in
the `comment_liked` signal. The regular Ash test suite also exercises the Spark
fixture over Mnesia. The PostgreSQL check also verifies relationship names and
delete options in Spark completion using the installed AshPostgres schema.

The same check also runs custom aggregates on PostgreSQL. An application-defined
helper supplies the implementation in a resource aggregate, an inline Ash
expression, and a query-local aggregate added by `prepare build(...)`. Each
form is compared with its native Ash equivalent over the same rows, including
an empty relationship.
