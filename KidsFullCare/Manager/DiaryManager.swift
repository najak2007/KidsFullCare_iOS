//
//  DiaryManager.swift
//  KidsFullCare
//
//  학생 일기를 Firestore 에 저장하고, 일기 작성 화면에 보여줄 날씨를 조회합니다.
//    - users/{uid}/diaries/{yyyyMMdd} : 일기 원문 (작성한 본인만 읽기)
//    - users/{uid}/moods/{yyyyMMdd}   : 기분만 따로 저장 (본인 + 연결된 부모 읽기)
//
//  Firestore 규칙은 문서 단위로만 읽기를 허용할 수 있어서, 부모에게 공개하는 기분을 별도 문서로 나눴습니다.
//
//  JS Interface: diarySave        → window.onNativediaryRegisterComplete / onNativediaryRegisterError
//                diaryWeatherReq  → window.onNativeDiaryWeather
//

import Foundation
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions

enum DiarySaveError: Error {
    case notSignedIn
    case invalidData
    case alreadyExists      // 같은 날짜의 일기가 이미 있음
    
    var code: String {
        switch self {
        case .notSignedIn: return "not-signed-in"
        case .invalidData: return "invalid-data"
        case .alreadyExists: return "exists"
        }
    }
}

final class DiaryManager {
    static let shared = DiaryManager()
    
    private init() {}
    
    private func userDocument(_ uid: String) -> DocumentReference {
        return Firestore.firestore().collection("users").document(uid)
    }
    
    /// 일기와 기분을 한 번에 저장합니다. (둘 중 하나만 저장되는 일이 없도록 batch 사용)
    /// - Parameter body: ["date": yyyyMMdd, "weather", "content", "mood", "overwrite": Bool]
    /// - Throws: 같은 날짜의 일기가 있고 overwrite 가 true 가 아니면 DiarySaveError.alreadyExists
    func save(_ body: [String: Any]) async throws {
        guard let uid = Auth.auth().currentUser?.uid else {
            throw DiarySaveError.notSignedIn
        }
        guard let date = body["date"] as? String, date.count == 8,
              let weather = body["weather"] as? String, !weather.isEmpty,
              let content = body["content"] as? String, !content.isEmpty,
              let mood = body["mood"] as? String, !mood.isEmpty
        else {
            throw DiarySaveError.invalidData
        }
        let overwrite = body["overwrite"] as? Bool ?? false
        
        let diaryRef = userDocument(uid).collection("diaries").document(date)
        let moodRef = userDocument(uid).collection("moods").document(date)
        
        // 오프라인이면 여기서 바로 실패합니다. (commit 은 오프라인에서 끝나지 않고 계속 기다립니다)
        let existing = try await diaryRef.getDocument(source: .server)
        if existing.exists && !overwrite {
            throw DiarySaveError.alreadyExists
        }
        
        let batch = Firestore.firestore().batch()
        batch.setData([
            "date": date,
            "weather": weather,
            "content": content,
            "mood": mood,
            "createdAt": existing.data()?["createdAt"] ?? FieldValue.serverTimestamp(),
            "updatedAt": FieldValue.serverTimestamp()
        ], forDocument: diaryRef)
        batch.setData([
            "date": date,
            "mood": mood,
            "updatedAt": FieldValue.serverTimestamp()
        ], forDocument: moodRef)
        try await batch.commit()
    }
    
    /// 학생의 최근 기분 (최신순). 부모 메인 화면용이며 일기 내용은 포함되지 않습니다.
    /// - Returns: [["date": yyyyMMdd, "mood": key]]
    func fetchRecentMoods(ofStudentUid studentUid: String, limit: Int = 7) async throws -> [[String: Any]] {
        guard !studentUid.isEmpty else { return [] }
        
        let snapshot = try await userDocument(studentUid)
            .collection("moods")
            .order(by: "date", descending: true)
            .limit(to: limit)
            .getDocuments()
        
        return snapshot.documents.compactMap { document -> [String: Any]? in
            guard let date = document.data()["date"] as? String,
                  let mood = document.data()["mood"] as? String
            else {
                return nil
            }
            return ["date": date, "mood": mood]
        }
    }
    
    /// 등록한 학교 위치 기준으로 그 날짜의 날씨를 조회합니다. (Cloud Function diaryWeather)
    /// - Returns: JS 로 그대로 넘길 값. 조회에 실패하면 weather 없이 date 와 reason 만 들어 있습니다.
    func fetchWeather(date: String) async -> [String: Any] {
        do {
            let result = try await Functions.functions(region: "asia-northeast3")
                .httpsCallable("diaryWeather")
                .call(["date": date])
            
            if let data = result.data as? [String: Any] {
                var payload: [String: Any] = ["date": date]
                payload["weather"] = data["weather"] as? String
                payload["reason"] = data["reason"] as? String
                return payload
            }
        } catch {
#if DEBUG
            print("날씨 조회 실패 date = \(date), error = \(error)")
#endif
        }
        return ["date": date, "reason": "error"]
    }
}
