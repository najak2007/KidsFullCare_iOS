//
//  DiaryManager.swift
//  KidsFullCare
//
//  학생 일기를 Firestore 에 저장하고, 일기 작성 화면에 보여줄 날씨를 조회합니다.
//    - users/{uid}/diaries/{yyyyMMdd} : 일기 원문 + 축약본(summary) (작성한 본인만 읽기)
//    - users/{uid}/moods/{yyyyMMdd}   : 기분만 따로 저장 (본인 + 연결된 부모 읽기)
//
//  summary 는 save 안에서 단말이 content 로 만들어 채우고, 줄일 내용이 없으면 "" 로 저장합니다.
//  글자 수 제한은 content 와 같이 따로 두지 않습니다.
//
//  저장에 성공한 일기는 단말(Realm, DiaryData)에도 남겨 두고, 읽을 때는 단말 → Firestore 순서로 찾습니다.
//  ※ Realm 은 스레드에 묶이므로 이 클래스의 단말 저장/조회는 메인 스레드에서만 실행됩니다.
//
//  Firestore 규칙은 문서 단위로만 읽기를 허용할 수 있어서, 부모에게 공개하는 기분을 별도 문서로 나눴습니다.
//  ※ summary 는 일기 내용의 일부이므로 부모가 읽을 수 있는 moods 문서에는 넣지 않습니다.
//
//  JS Interface: diarySave        → window.onNativediaryRegisterComplete / onNativediaryRegisterError
//                diaryLoadReq     → window.onNativeDiaryLoaded
//                diaryWeatherReq  → window.onNativeDiaryWeather
//

import Foundation
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions
import RealmSwift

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

@MainActor
final class DiaryManager {
    static let shared = DiaryManager()

    private init() {}

    private func userDocument(_ uid: String) -> DocumentReference {
        return Firestore.firestore().collection("users").document(uid)
    }

    /// 일기와 기분을 한 번에 저장합니다. (둘 중 하나만 저장되는 일이 없도록 batch 사용)
    /// summary 는 JS 에서 받지 않고 이 메소드 안에서 content 로 만들어 일기와 함께 저장합니다.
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

        // content 를 줄인 내용을 담습니다. 줄일 내용이 없으면 "" 그대로 저장됩니다.
        var summary = ""

        // summary 처리하는 곳

        let batch = Firestore.firestore().batch()
        batch.setData([
            "date": date,
            "weather": weather,
            "content": content,
            "summary": summary,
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

        // Firestore 저장이 끝난 뒤에만 단말에 저장해서 두 곳의 내용이 어긋나지 않게 합니다.
        saveLocal(uid: uid, date: date, weather: weather, content: content, summary: summary, mood: mood)
    }

    /// 로그인한 학생 본인이 그 날짜에 저장한 일기를 읽어옵니다.
    /// 단말에 저장된 일기가 있으면 네트워크를 쓰지 않고 바로 돌려주고, 없을 때만 Firestore 에서 읽어 단말에 저장합니다.
    /// - Returns: JS 로 그대로 넘길 값. 저장된 일기가 없으면 date 만, 조회에 실패하면 error = true 가 들어 있습니다.
    ///   summary 필드가 없던 때 저장된 일기는 summary 가 빈 문자열입니다.
    func loadDiary(date: String) async -> [String: Any] {
        guard let uid = Auth.auth().currentUser?.uid, date.count == 8 else {
            return ["date": date, "error": true]
        }

        if let local = loadLocal(uid: uid, date: date) {
            return ["date": date, "diary": local]
        }

        do {
            let snapshot = try await userDocument(uid).collection("diaries").document(date).getDocument()
            guard snapshot.exists, let data = snapshot.data() else {
                return ["date": date]
            }
            let weather = data["weather"] as? String ?? ""
            let content = data["content"] as? String ?? ""
            let summary = data["summary"] as? String ?? ""
            let mood = data["mood"] as? String ?? ""

            saveLocal(uid: uid, date: date, weather: weather, content: content, summary: summary, mood: mood)
            return ["date": date, "diary": ["weather": weather, "content": content, "summary": summary, "mood": mood]]
        } catch {
#if DEBUG
            print("일기 조회 실패 date = \(date), error = \(error)")
#endif
            return ["date": date, "error": true]
        }
    }

    // MARK: - 단말 저장 (Realm)

    private func loadLocal(uid: String, date: String) -> [String: String]? {
        let realm = RealmManager.shared.realm
        guard let saved = realm.objects(DiaryData.self)
                .filter("uid == %@ AND date == %@", uid, date)
                .first
        else {
            return nil
        }
        return ["weather": saved.weather, "content": saved.content, "summary": saved.summary, "mood": saved.mood]
    }

    /// 단말 저장은 실패해도 Firestore 에 일기가 있으므로 오류로 다루지 않습니다.
    private func saveLocal(uid: String, date: String, weather: String, content: String, summary: String, mood: String) {
        let realm = RealmManager.shared.realm
        do {
            try realm.write {
                // 같은 날짜의 이전 내용은 지우고 새로 저장합니다.
                realm.delete(realm.objects(DiaryData.self).filter("uid == %@ AND date == %@", uid, date))

                let diary = DiaryData()
                diary.uid = uid
                diary.date = date
                diary.weather = weather
                diary.content = content
                diary.summary = summary
                diary.mood = mood
                diary.savedAt = Date()
                realm.add(diary)
            }
        } catch {
#if DEBUG
            print("일기 단말 저장 실패 date = \(date), error = \(error)")
#endif
        }
    }

    /// 회원 초기화 때 이 단말에 남은 일기를 모두 지웁니다.
    func deleteLocalDiaries(uid: String) {
        let realm = RealmManager.shared.realm
        do {
            try realm.write {
                realm.delete(realm.objects(DiaryData.self).filter("uid == %@", uid))
            }
        } catch {
#if DEBUG
            print("일기 단말 삭제 실패: \(error)")
#endif
        }
    }

    /// 학생의 최근 기분 (최신순). 부모 메인 화면용이며 일기 내용(content, summary)은 포함되지 않습니다.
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
