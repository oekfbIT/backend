//
//  File.swift
//  oekfbbackend
//
//  Created by Alon Yakoby on 18.12.25.
//

import Foundation
import Vapor
import Fluent


// MARK: - News Endpoints
extension AppController {
    func setupNewsRoutes(on root: RoutesBuilder) {
        let news = root.grouped("news")

        news.get("all", use: getAllNews)
        news.get("strafsenat", use: getStrafsenatNews)
        news.get(":id", use: ArticleViews.detail)
        NewsEngagement.register(news)
    }

    // 1️⃣ GET /app/news/all
    func getAllNews(req: Request) async throws -> [NewsItem] {
        try await NewsItem.query(on: req.db)
            .sort(\.$created, .descending)
            .all()
    }

    // 2️⃣ GET /app/news/strafsenat
    func getStrafsenatNews(req: Request) async throws -> [NewsItem] {
        try await NewsItem.query(on: req.db)
            .group(.or) { group in
                group.filter(\NewsItem.$tag == "strafsenat")
                group.filter(\NewsItem.$tag == "strafsenat ")
            }
            .sort(\.$created, .descending)
            .all()
    }
}
