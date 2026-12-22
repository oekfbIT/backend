//
//  File.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 18.12.25.
//

import Foundation
import Vapor
import Fluent

// MARK: - Stadium Endpoints
extension AppController {

    func setupPublicStadiumDetailRoute(on root: RoutesBuilder) {
        root.grouped("stadium").get(":id", use: getStadiumByID)
        root.grouped("stadium").get(":id", "forecast", use: getStadiumForecast)
    }
    
    func setupStadiumRoutes(on root: RoutesBuilder) {
        let stadium = root.grouped("stadium")

        stadium.get("all", use: getAllStadiums)
        stadium.get("bundesland", ":bundesland", use: getStadiumsByBundesland)
    }

    func getAllStadiums(req: Request) async throws -> [Stadium] {
        try await Stadium.query(on: req.db)
            .sort(\.$name, .ascending)
            .all()
    }

    // GET /app/stadium/:stadiumID
    func getStadiumByID(req: Request) async throws -> AppStadiumWithForecast {
        // 1️⃣ Extract the stadium ID as a String (MongoDB uses string-based _id)
        guard let stadiumID = req.parameters.get("id", as: UUID.self) else {
            throw Abort(.badRequest, reason: "Missing or invalid stadium ID.")
        }

        // 2️⃣ Find stadium by ID
        guard let stadium = try await Stadium.find(stadiumID, on: req.db) else {
            throw Abort(.notFound, reason: "Stadium not found.")
        }

        // 3️⃣ Fetch live weather forecast
        let forecast = try await stadium.getWeatherForecast(on: req)

        // 4️⃣ Combine both in a single response
        return AppStadiumWithForecast(stadium: stadium, forecast: forecast)
    }

    struct MatchStadiumForecast: Content {
        let stadium: Stadium
        let forecast: Stadium.WeatherResponse?
        let currentForecast: Stadium.WeatherResponse?
    }

    func getStadiumForecast(req: Request) async throws -> MatchStadiumForecast {
        let stadiumID = try req.parameters.require("id", as: UUID.self)
        guard let stadium = try await Stadium.find(stadiumID, on: req.db) else { throw Abort(.notFound) }
        let now = Date()
        let requested: Date?
        if let value = req.query[String.self, at: "at"] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) else {
                throw Abort(.badRequest, reason: "Invalid forecast timestamp.")
            }
            requested = date
        } else { requested = nil }
        let target = requested.flatMap { $0 >= now && $0.timeIntervalSince(now) < 16 * 86400 ? $0 : nil }
        if let target, let forecast = try? await stadium.getWeatherForecast(on: req, at: target) {
            return .init(stadium: stadium, forecast: forecast, currentForecast: nil)
        }
        let current = try? await stadium.getWeatherForecast(on: req, at: now)
        return .init(stadium: stadium, forecast: nil, currentForecast: current)
    }

    // 3️⃣ GET /app/stadiums/bundesland/:bundesland
    func getStadiumsByBundesland(req: Request) async throws -> [Stadium] {
        guard let bundeslandRaw = req.parameters.get("bundesland", as: String.self),
              let bundesland = Bundesland(rawValue: bundeslandRaw) else {
            throw Abort(.badRequest, reason: "Invalid or missing Bundesland.")
        }

        return try await Stadium.query(on: req.db)
            .filter(\.$bundesland == bundesland)
            .sort(\.$name, .ascending)
            .all()
    }
}


