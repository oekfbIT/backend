// Run in mongosh after selecting the application database. Set PLAYER_SID
// to inspect one SID and its transfer history, or omit it to inventory groups.
const sid = String(process.env.PLAYER_SID || '').trim();
if (db.getName() !== process.env.EXPECTED_DATABASE) {
    throw new Error('EXPECTED_DATABASE must match the selected application database.');
}

if (sid) {
    const profiles = db.players.find({ sid }, {
        name: 1, sid: 1, teamID: 1, eligibility: 1, playerIdentityID: 1,
    }).toArray().map(({ _id, ...profile }) => ({ id: _id, ...profile }));
    const ids = profiles.map(profile => profile.id).filter(Boolean);
    const teams = db.teams.find({ _id: { $in: profiles.map(profile => profile.teamID).filter(Boolean) } }, {
        teamName: 1, league: 1,
    }).toArray();
    const transfers = db.transfers.find({ player: { $in: ids } }, {
        player: 1, origin: 1, originName: 1, team: 1, teamName: 1, status: 1,
        seasonID: 1, created: 1, withdrawn: 1,
    }).sort({ created: -1 }).limit(50).toArray();
    print(EJSON.stringify({ profiles, teams, transfers }, null, 2));
} else {
    const candidates = db.players.aggregate([
        { $match: { sid: { $type: 'string' } } },
        { $project: {
            sid: { $trim: { input: '$sid' } },
            name: { $toLower: { $trim: { input: { $ifNull: ['$name', ''] } } } },
            birthday: { $trim: { input: { $ifNull: ['$birthday', ''] } } },
            teamID: 1, playerIdentityID: 1,
        } },
        { $match: { sid: { $ne: '' } } },
        { $group: {
            _id: '$sid',
            count: { $sum: 1 },
            names: { $addToSet: '$name' },
            birthdays: { $addToSet: '$birthday' },
            profiles: { $push: { id: '$_id', teamID: '$teamID', playerIdentityID: '$playerIdentityID' } },
        } },
        { $match: { count: { $gt: 1 } } },
        { $sort: { _id: 1 } },
    ]).toArray();
    const groups = candidates.map(({ _id, names, birthdays, profiles }) => ({
        sid: _id,
        corroborated: names.length === 1 && Boolean(names[0]) &&
            birthdays.length === 1 && Boolean(birthdays[0]),
        profiles,
    }));
    const corroborated = groups.filter(group => group.corroborated).length;
    const result = {
        totalGroups: groups.length,
        corroborated,
        needsReview: groups.length - corroborated,
        groupsWithExistingLinks: groups.filter(group => group.profiles.some(profile => profile.playerIdentityID)).length,
    };
    if (process.env.INCLUDE_GROUP_DETAILS === '1') result.groups = groups;
    print(EJSON.stringify(result, null, 2));
}
