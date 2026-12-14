// Apply one reviewed SID group from the audit. REVIEWED_GROUP_FILE must
// contain an Extended JSON object with sid and a profiles array of { id }.
const fs = require('fs');
const expected = process.env.EXPECTED_DATABASE;
const reviewedFile = process.env.REVIEWED_GROUP_FILE;
if (!expected || db.getName() !== expected || !reviewedFile) {
    throw new Error('Set EXPECTED_DATABASE and REVIEWED_GROUP_FILE.');
}

const { sid, profiles } = EJSON.parse(fs.readFileSync(reviewedFile, 'utf8'));
const ids = Array.isArray(profiles) ? profiles.map(profile => profile.id) : [];
const key = value => EJSON.stringify(value);
if (typeof sid !== 'string' || !sid.trim() || ids.length < 2 ||
    ids.some(id => !id) || new Set(ids.map(key)).size !== ids.length) {
    throw new Error('A reviewed SID and at least two unique profile IDs are required.');
}

const session = db.getMongo().startSession();
try {
    session.withTransaction(() => {
        const players = session.getDatabase(expected).players;
        const records = players.find({ _id: { $in: ids } }, {
            sid: 1, playerIdentityID: 1,
        }).toArray().map(({ _id, ...record }) => ({ id: _id, ...record }));
        if (records.length !== ids.length || new Set(records.map(record => key(record.id))).size !== ids.length ||
            records.some(record => typeof record.sid !== 'string' || record.sid.trim() !== sid.trim())) {
            throw new Error('The reviewed profiles no longer match their SID. Refresh the audit.');
        }

        const identities = new Map(records.filter(record => record.playerIdentityID)
            .map(record => [key(record.playerIdentityID), record.playerIdentityID]));
        if (identities.size > 1) throw new Error('The reviewed profiles already belong to different identities.');
        // Use the first reviewed profile UUID as a stable group key on the
        // first run. Keep any existing key across retries and later reviews.
        const identity = identities.values().next().value ?? records.find(record => key(record.id) === key(ids[0])).id;
        if (players.findOne({ playerIdentityID: identity, _id: { $nin: ids } }, { _id: 1 })) {
            throw new Error('An existing linked profile is missing from this review.');
        }
        players.updateMany({ _id: { $in: ids }, playerIdentityID: null }, { $set: { playerIdentityID: identity } });
    });
    print(EJSON.stringify({ sid, linkedProfiles: ids.length }));
} finally {
    session.endSession();
}
