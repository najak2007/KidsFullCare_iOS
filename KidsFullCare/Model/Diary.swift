//
//  Diary.swift
//  KidsFullCare
//
//  Created by najak on 12/17/26.
//

import FoundationModels

@Generable
struct Diary {
    @Guide(description: "일기 제목, 15자 이내")
    var title: String
    @Guide(description: "1인칭 과거형 일기 본문")
    var body: String
}

enum DiaryError: Error { case unavailable }
