# swarm-pg

A client for PostgreSQL, written in [swarm](https://github.com/bllyanos/swarmlang) alone. It is
experimental, like swarm itself.

```sh
swarm add git@github.com:bllyanos/swarm-pg.git
```

It is imported as `pg`, and needs swarm 0.1.1.

```swarm
import io
import pg

struct User do
  id: Int
  name: String
  age: Option[Int]
end

fn work() Result[Void, String] do
  db = pg.connect("postgres://app:secret@localhost/shop")?
  call Run("create table if not exists users (id bigserial primary key, name text not null, age int)") on db?

  call Run("insert into users (name, age) values ($1, $2)", ("ada", 36)) on db?
  users: List[User] = call Query("select * from users where age >= $1", 18) on db?
  first: Option[String] = call First("select name from users order by id") on db?

  io.print(users, first)
  Ok()
end

fn main() do
  io.print(work())
end
```

[sworm](https://github.com/bllyanos/sworm) makes tables of structs with it, and asks for their rows.

## Statements

| | |
| --- | --- |
| `call Run(sql)` | how many rows it changed. Can be several statements with `;`, which count together |
| `call Run(sql, values)` | the same for one statement, with values for its places |
| `call Query(sql, values)` | all rows |
| `call First(sql, values)` | the first row, if there is any |

- **Values never stand in the text of a statement**, so nobody can break out of them. A tuple or a list
  fills `$1`, `$2` and so on, and one value fills `$1`. A struct or a map fills `:name`.
- **A list is several values.** One value that is a list stands in another one:
  `call Query("... where id = any($1)", [[1, 2, 3]])`.
- **A row** becomes a struct or a map by the names of its columns, a tuple by their order, or a single
  value. `@pg.Name("created_at")` before a field gives it another name in tables.
- A statement with values is prepared once for each connection, and only sent again after that.
- **`call` gives up after 5 seconds**, as always in swarm, and the server goes on. `within 60_000` waits
  longer, and `?statement_timeout=5000` in the address stops the server too.

| Postgres | swarm |
| --- | --- |
| `int2`, `int4`, `int8` | `Int` |
| `float4`, `float8` | `Float` |
| `numeric` | `Decimal`, with all of its digits |
| `bool` | `Bool` |
| `timestamptz`, `timestamp` | `Int`, a moment as in `time.now()`. `created::text` gives a text |
| `json`, `jsonb` | any type that fits, or `Json` |
| `bytea` | `String` in base64: `bytes.to_base64(data)` and `bytes.from_base64(text)` |
| lists, like `int[]` | `List` |
| all others, like `text`, `uuid`, `date` and enums | `String`, or a type whose shapes have no fields |
| NULL | `None` |

## Transactions

```swarm
moved = pg.transaction(db, tx -> do
  call Run("update accounts set amount = amount - $1 where id = $2", (10, from)) on tx?
  call Run("update accounts set amount = amount + $1 where id = $2", (10, to)) on tx
end)
```

- All of it counts if the function gives an `Ok`. An `Err` or a crash takes everything back, and so does
  a statement that failed, even if nobody looked at its `Err`.
- **Only what goes to `tx` belongs to it.** With `db` it goes over another connection.
- `pg.transaction(tx, ...)` in there can fail on its own.

## Mistakes

An `Err` is a text with the code of Postgres at its end, and `pg.code` finds that:

```swarm
match call Run("insert into users (name) values ($1)", name) on db do
  Ok(_) -> "welcome"
  Err(why) -> if pg.code(why) == Some("23505") do "this name is taken" else "sorry" end
end
```

If a connection breaks, the next statement makes a new one. The one that was on its way is an `Err`, as
nobody knows whether it was done. It is never sent twice.

## The address

`postgres://name:password@host:5432/database`, and behind a `?` with `&` between them:

- `sslmode=require`: everything goes over TLS. **The server always has to prove who it is**, as with
  `verify-full` elsewhere. `sslrootcert=ca.pem` names the certificates to trust, if they are not those of
  the system. Without `sslmode`, nothing is encrypted.
- `pool=20`: at most so many connections. It is 10 if nothing is said, and they are made when needed.
- Whatever Postgres knows, like `statement_timeout=5000`, `search_path=shop` or `application_name=shop`.

The password goes by SCRAM. MD5 is refused, and a password in the open only goes over TLS.

## What it cannot do yet

- `copy`, `listen` and `notify`, and reading a very large answer piece by piece: all rows are in the
  memory at once.
- Whoever waits stands in line behind one connection of the pool, and not behind the first that gets
  free. This matters if some statements take much longer than others.
- Stopping a statement on the server when nobody waits for it any more, other than with
  `statement_timeout`.

## Tests

`./test.sh` starts a Postgres in Docker, runs the tests, and takes it away again. `./test.sh postgres:18`
takes another version.
