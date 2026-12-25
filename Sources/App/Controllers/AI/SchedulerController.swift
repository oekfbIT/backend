import Vapor
import Fluent
import Queues

struct TestJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Test Job is running every second.")
        print("Test Job is running every second.")
    }
}

struct UnlockPlayerJob: AsyncScheduledJob {
    
    func run(context: QueueContext) async throws {
        context.logger.info("Unlock Job is running.")
        try await Player.query(on: context.application.db)
            .filter(\.$eligibility == .Gesperrt)
            .filter(\.$blockdate != nil)
            .filter(\.$blockdate <= Date.viennaNow)
            .filter(\.$staffBlockdate == nil)
            .filter(\.$staffMatchSuspended != true)
            .set(\.$eligibility, to: .Spielberechtigt)
            .update()
        try await DisciplineService(db: context.application.db).recoverSuspensions()
        try await DisciplinarySuspensions(db: context.application.db).synchronizeAll()
    }
}

struct CloseDisciplinaryReplyWindowsJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        let service = DisciplineService(db: context.application.db)
        try await service.closeExpiredReplies(logger: context.logger)
        try await service.recoverFines(logger: context.logger)
    }
}

struct DressLockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Dress Lock Job is running.")
        print("Dress Lock Job is running.")

        // Job logic
        // Get the first item for TransferSettings (as there should be only 1 on the system) and set the isDressChangeOpen to false
        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isDressChangeOpen = false
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isDressChangeOpen set to false.")
        }
    }
}

struct CancelLockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Cancel Job is running.")
        print("Cancel Job is running.")

        // Job logic
        // Get the first item for TransferSettings (as there should be only 1 on the system) and set the isDressChangeOpen to false
        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isCancelPossible = false
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isCancelPossible set to false.")
        }
    }
}

struct PostponeLockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Postpone Lock Job is running.")
        print("Postpone Lock Job is running.")

        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isPostponePossible = false
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isPostponePossible set to false.")
        }
    }
}

struct CancelUnlockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Cancel Unclock Job is running.")
        print("Cancel Unlock Job is running.")

        // Job logic
        // Get the first item for TransferSettings (as there should be only 1 on the system) and set the isDressChangeOpen to true
        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isCancelPossible = true
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isCancelPossible set to true.")
        }
    }
}

struct PostponeUnlockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Postpone Unlock Job is running.")
        print("Postpone Unlock Job is running.")

        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isPostponePossible = true
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isPostponePossible set to true.")
        }
    }
}

struct DressUnlockJob: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Dress Unlock Job is running.")
        print("Dress Unlock Job is running.")

        // Job logic
        // Get the first item for TransferSettings (as there should be only 1 on the system) and set the isDressChangeOpen to true
        if let transferSetting = try await TransferSettings.query(on: context.application.db).first() {
            transferSetting.isDressChangeOpen = true
            try await transferSetting.save(on: context.application.db)
            context.logger.info("TransferSettings isDressChangeOpen set to true.")
        }
    }
}


struct ResetTeamFlags: AsyncScheduledJob {
    func run(context: QueueContext) async throws {
        context.logger.info("Reset the team Flags.")
        print("Reset the team Flags Job is running.")
        
        // Fetch teams with overdraft flag true
        let teams = try await Team.query(on: context.application.db)
            .filter(\.$overdraft == true)
            .all()
        
        for team in teams {
            // Check if the balance is available and is 0 or above.
            if let balance = team.balance, balance >= 0 {
                team.overdraft = false
                team.overdraftDate = nil
                try await team.save(on: context.application.db)
                context.logger.info("Reset overdraft flag for team \(team.teamName) (ID: \(team.id?.uuidString ?? "unknown")).")
            }
        }
    }
}
