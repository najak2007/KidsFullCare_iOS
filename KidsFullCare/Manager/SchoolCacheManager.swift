//
//  SchoolCacheManager.swift
//  KidsFullCare
//
//  WebView(JS)가 네트워크로 조회한 결과를 Realm 에 저장하고 다시 읽어줍니다.
//    - 학교 시간표 (key: "timetable|...") → SchoolInfoData.timeTables
//    - 급식식단    (key: "lunch|...")     → SchoolInfoData.lunchTables
//  JS Interface: schoolCacheGet / schoolCacheSave → window.onNativeSchoolCache
//
//  ※ Realm 은 스레드에 묶이므로 메인 스레드(WKScriptMessageHandler 콜백)에서만 호출합니다.
//

import Foundation
import RealmSwift

final class SchoolCacheManager {
    static let shared = SchoolCacheManager()
    
    /// 이 기간보다 오래된 시간표/급식식단은 다음 저장 때 함께 정리합니다.
    private let maxAge: TimeInterval = 60 * 60 * 24 * 90
    
    /// JS 의 buildCacheKey(type, ...) 에서 넘어오는 type
    private static let lunchType = "lunch"
    
    private init() {}
    
    // MARK: - 시간표 / 급식식단
    
    /// - Parameters:
    ///   - key: 조회 조건 (시간표: 학교코드/학년/반/기간, 급식식단: 학교코드/기간)
    ///   - data: JS가 넘겨준 조회 결과 (JSON으로 변환 가능한 배열)
    ///   - meta: ["eduOfficeCode", "sdSchulCode", "grade", "classNm", "startDate", "endDate", "school": [학교 정보]]
    @discardableResult
    func save(key: String, data: Any, meta: [String: Any]) -> Bool {
        guard !key.isEmpty,
              JSONSerialization.isValidJSONObject(data),
              let jsonData = try? JSONSerialization.data(withJSONObject: data, options: []),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else {
            return false
        }
        
        let isLunch = Self.cacheType(of: key) == Self.lunchType
        let eduOfficeCode = Self.string(meta["eduOfficeCode"])
        let sdSchulCode = Self.string(meta["sdSchulCode"])
        let grade = Self.string(meta["grade"])
        let classNm = Self.string(meta["classNm"])
        
        guard !sdSchulCode.isEmpty else { return false }
        
        let realm = RealmManager.shared.realm
        
        do {
            try realm.write {
                let school: SchoolInfoData
                
                if let saved = findSchool(in: realm, eduOfficeCode: eduOfficeCode, sdSchulCode: sdSchulCode, grade: grade, classNm: classNm) {
                    school = saved
                } else {
                    let info = meta["school"] as? [String: Any] ?? [:]
                    school = SchoolInfoData()
                    school.id = "School\(Date().getDataID())"
                    school.registerDate = Date()
                    school.ATPT_OFCDC_SC_CODE = eduOfficeCode
                    school.SD_SCHUL_CODE = sdSchulCode
                    school.GRADE = grade
                    school.CLASS_NM = classNm
                    school.SCHUL_NM = Self.string(info["SCHUL_NM"])
                    school.SCHUL_KND_SC_NM = Self.string(info["SCHUL_KND_SC_NM"])
                    school.LCTN_SC_NM = Self.string(info["LCTN_SC_NM"])
                    school.FOND_SC_NM = Self.string(info["FOND_SC_NM"])
                    school.ORG_RDNMA = Self.string(info["ORG_RDNMA"])
                    school.ORG_RDNDA = Self.string(info["ORG_RDNDA"])
                    school.ORG_TELNO = Self.string(info["ORG_TELNO"])
                    realm.add(school)
                }
                
                // 같은 조건으로 저장된 값과 오래된 값은 지우고 새로 저장합니다.
                let expireDate = Date().addingTimeInterval(-maxAge)
                
                if isLunch {
                    for index in school.lunchTables.indices.reversed() {
                        let saved = school.lunchTables[index]
                        if saved.cacheKey == key || saved.savedAt < expireDate {
                            school.lunchTables.remove(at: index)
                        }
                    }
                    
                    let lunch = SchoolLunchData()
                    lunch.cacheKey = key
                    lunch.startDate = Self.string(meta["startDate"])
                    lunch.endDate = Self.string(meta["endDate"])
                    lunch.savedAt = Date()
                    lunch.resultsJSON = jsonString
                    school.lunchTables.append(lunch)
                    return
                }
                
                for index in school.timeTables.indices.reversed() {
                    let saved = school.timeTables[index]
                    if saved.cacheKey == key || saved.savedAt < expireDate {
                        school.timeTables.remove(at: index)
                    }
                }
                
                let timeTable = SchoolTimeTableData()
                timeTable.cacheKey = key
                timeTable.startDate = Self.string(meta["startDate"])
                timeTable.endDate = Self.string(meta["endDate"])
                timeTable.savedAt = Date()
                timeTable.resultsJSON = jsonString
                school.timeTables.append(timeTable)
            }
            return true
        } catch {
#if DEBUG
            print("SchoolCache 저장 실패 key = \(key), error = \(error)")
#endif
            return false
        }
    }
    
    /// - Returns: ["key", "savedAt"(ms), "data", "dateTimeEvents"]. 저장된 값이 없으면 nil
    func load(key: String) -> [String: Any]? {
        guard !key.isEmpty else { return nil }
        
        let realm = RealmManager.shared.realm
        
        if Self.cacheType(of: key) == Self.lunchType {
            // 급식은 학교 단위라서, 같은 학교의 다른 학년/반으로 저장된 값도 그대로 씁니다.
            guard let school = realm.objects(SchoolInfoData.self)
                    .filter("ANY lunchTables.cacheKey == %@", key)
                    .first,
                  let lunch = school.lunchTables.first(where: { $0.cacheKey == key }),
                  let jsonData = lunch.resultsJSON.data(using: .utf8),
                  let results = try? JSONSerialization.jsonObject(with: jsonData, options: [])
            else {
                return nil
            }
            
            return [
                "key": key,
                "savedAt": Int(lunch.savedAt.timeIntervalSince1970 * 1000),
                "data": results
            ]
        }
        
        guard let school = realm.objects(SchoolInfoData.self)
                .filter("ANY timeTables.cacheKey == %@", key)
                .first,
              let timeTable = school.timeTables.first(where: { $0.cacheKey == key }),
              let jsonData = timeTable.resultsJSON.data(using: .utf8),
              let results = try? JSONSerialization.jsonObject(with: jsonData, options: [])
        else {
            return nil
        }
        
        return [
            "key": key,
            "savedAt": Int(timeTable.savedAt.timeIntervalSince1970 * 1000),
            "data": results,
            "dateTimeEvents": school.dateTimeEventDictionaries
        ]
    }
    
    // MARK: - 등교/하교 시간 (dateTimeEvents)
    
    /// 날짜(yyyyMMdd)를 Key로 등교/하교 시간을 저장합니다. 같은 날짜가 있으면 그 항목을 고치고,
    /// nil 로 넘긴 값은 기존 값을 그대로 둡니다. (등교 때는 arrivalTime 만, 하교 때는 departureTime 만 넘기면 됩니다)
    @discardableResult
    func saveDateTimeEvent(eduOfficeCode: String,
                           sdSchulCode: String,
                           grade: String,
                           classNm: String,
                           date: String,
                           arrivalTime: String? = nil,
                           departureTime: String? = nil) -> Bool {
        let realm = RealmManager.shared.realm
        
        guard !date.isEmpty,
              let school = findSchool(in: realm, eduOfficeCode: eduOfficeCode, sdSchulCode: sdSchulCode, grade: grade, classNm: classNm)
        else {
            return false
        }
        
        do {
            try realm.write {
                let event: SchoolDateTimeEvent
                
                if let saved = school.dateTimeEvents.first(where: { $0.date == date }) {
                    event = saved
                } else {
                    event = SchoolDateTimeEvent()
                    event.date = date
                    school.dateTimeEvents.append(event)
                }
                
                if let arrivalTime { event.arrivalTime = arrivalTime }
                if let departureTime { event.departureTime = departureTime }
            }
            return true
        } catch {
#if DEBUG
            print("dateTimeEvents 저장 실패 date = \(date), error = \(error)")
#endif
            return false
        }
    }
    
    // MARK: - Private
    
    private func findSchool(in realm: Realm, eduOfficeCode: String, sdSchulCode: String, grade: String, classNm: String) -> SchoolInfoData? {
        return realm.objects(SchoolInfoData.self)
            .filter("ATPT_OFCDC_SC_CODE == %@ AND SD_SCHUL_CODE == %@ AND GRADE == %@ AND CLASS_NM == %@",
                    eduOfficeCode, sdSchulCode, grade, classNm)
            .first
    }
    
    /// key 의 첫 구간이 type 입니다. 예) "lunch|B10|7010057|20261116|20261116" → "lunch"
    private static func cacheType(of key: String) -> String {
        return key.components(separatedBy: "|").first ?? ""
    }
    
    /// JS 에서 문자열/숫자 어느 쪽으로 와도 문자열로 맞춥니다.
    private static func string(_ value: Any?) -> String {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return ""
        }
    }
}
