//  Copyright © 2023.
//  Alon Yakobichvili
//  All rights reserved.

import Fluent

let app_migrations: [Migration] = [
    UserMigration(),
    MeistercupDemoMigration(),
    UserPermissionsMigration(),
    TeamMigration(),
    PlayerMigration(),
    LeagueMigration(),
    LeagueAddLogoMigration(),
    LeagueAddCategoryMigration(),
    MatchMigration(),
    StadiumMigration(),
    UserVerificationTokenMigration(),
    TokenMigration(),
    ConversationMigration(),
    NewsItemMigration(),
    RechnungMigration(),
    TransferMigration(),
    TransferSettingsMigration(),
    TransferSettingsPostponeMigration(),
    MatchEventMigration(),
    StrafsenatMigration(),
    MatchAchivementMigration(),
    PostponeRequestMigration(),
    RuleMigration(),
    CreateDeviceToken(),
    CreatePushNotificationLog(),
    CreateSavedPushDevice(),
    AddPushNotificationResultFields(),
    SponsorMigration(),
    VerificationCodeMigration(),
    CreateFollowSubscription(),
    CreateFollowPushDevice(),
    VoteItemMigration(),
    LegalSectionMigration(),
    StaticPageContentSeedMigration(),
    SponsorDisplayFieldsMigration(),
    SponsorFooterLogoMigration(),
    SeasonTeamMigration(),
    SeasonDateRangeMigration(),
    StatsQueryIndexesMigration(),
    CommentaryIndexesMigration(),
    TickerIndexes(),
    CommentarySeasonIndexesMigration(),
    PreviewFeedbackIndexesMigration(),
    PrimaryLeagueOverviewIndexesMigration(),
    NewsEngagementIndexes(),
    RefereeActiveMigration(),
    AchievementMigration(),
    TeamStripeTopUpMigration(),
    FeeSettingsMigration(),
    CreateOffers(),
    TeamPresidentMigration(),
    SeasonTransferRulesMigration(),
    LinkedPlayerProfilesMigration(),
    FrozenPlayerHistoryIndexMigration(),
    PlayerAccountIndexes(),
    PlayerInvitationCodeIndexes(),
    DisciplinarySuspensionsMigration(),
    DisciplinaryPenaltiesMigration(),
    InitialMatchSuspensionsMigration(),
    FixtureSuspensionsMigration(),
    AdminTransferOverrideMigration(),
    TransferCalendarMigration(),
    PulseCommunityIndexesMigration(),
    TeamStoryPermissionsMigration(),
    PlayerDepartureMigration(),
    TeamChatIndexes(),
    TeamInventoryIndexes(),
    SeasonBreakMigration(),
    LeaguePlacesMigration()
]

struct UserMigration { }
struct TeamMigration { }
struct PlayerMigration { }
struct LeagueMigration { }
struct LeagueAddLogoMigration { }
struct MatchMigration { }
struct StadiumMigration { }
struct UserVerificationTokenMigration { }
struct TokenMigration { }
struct TeamRegistrationMigration { }
struct ConversationMigration { }
struct NewsItemMigration {}
struct RechnungMigration { }
struct TransferMigration { }
struct TransferSettingsMigration { }
struct MatchEventMigration { }
struct StrafsenatMigration { }
struct MatchAchivementMigration {}
struct PostponeRequestMigration {}
struct RuleMigration {}
struct CreateDeviceToken {}
struct CreatePushNotificationLog {}
struct CreateSavedPushDevice {}
struct AddPushNotificationResultFields {}
struct SponsorMigration {}
struct VerificationCodeMigration {}
struct VoteItemMigration {}
