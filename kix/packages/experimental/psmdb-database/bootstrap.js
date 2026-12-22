// Create or update one database user on a MongoDB replica set. The Job of
// psmdb-database runs this file with mongosh, and every step can run again.

const env = process.env;

// The password goes into a connection string without escaping, because the
// kubelet expands it there. MongoDB itself would accept any other character.
if (!/^[A-Za-z0-9._~-]+$/.test(env.NEW_PASSWORD)) {
  print(
    "The password of MongoDB user " + env.NEW_USER + " is empty or contains " +
      "a character other than letters, digits, '.', '_', '~', and '-', which " +
      "the application's connection string cannot hold. Change the password in " +
      "the Secret of deps.password on the psmdb-database instance, and deploy " +
      "again."
  );
  quit(1);
}

const login =
  encodeURIComponent(env.ADMIN_USER) + ":" + encodeURIComponent(env.ADMIN_PASSWORD);
const uri =
  "mongodb://" + login + "@" + env.MONGODB_HOSTS + "/admin?replicaSet=" +
  encodeURIComponent(env.MONGODB_REPLICA_SET) +
  "&authSource=admin&serverSelectionTimeoutMS=60000";

const target = connect(uri).getSiblingDB(env.DATABASE);
const user = {
  pwd: env.NEW_PASSWORD,
  roles: JSON.parse(env.ROLES).map((role) => ({ role, db: env.DATABASE })),
};

if (target.getUser(env.NEW_USER) === null) {
  target.createUser({ user: env.NEW_USER, ...user });
  print("created user " + env.NEW_USER + " on database " + env.DATABASE);
} else {
  target.updateUser(env.NEW_USER, user);
  print("updated user " + env.NEW_USER + " on database " + env.DATABASE);
}
