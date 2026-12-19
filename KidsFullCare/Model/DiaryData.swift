//
//  DiaryData.swift
//  KidsFullCare
//
//  단말에 저장하는 일기. Firestore users/{uid}/diaries/{date} 의 사본이며,
//  일기 작성 화면에서 날짜를 고르면 Firestore 보다 먼저 읽습니다. (DiaryManager.loadDiary)
//

import Foundation
import RealmSwift

class DiaryData: Object {
    @Persisted dynamic var uid: String = ""                 // 작성한 학생의 Firebase uid (한 단말을 여러 계정이 쓸 때 구분)
    @Persisted dynamic var date: String = ""                // 일기 날짜 (yyyyMMdd). uid + date 로 하나만 저장
    @Persisted dynamic var weather: String = ""             // sunny / cloudy / rainy / snowy
    @Persisted dynamic var content: String = ""             // 일기 본문
    @Persisted dynamic var mood: String = ""                // happy / excited / calm / soso / sad / angry / worried / tired
    @Persisted dynamic var savedAt: Date = Date()           // 단말에 저장한 시각
    @Persisted dynamic var summary: String = ""             // 일기 본문을 요청
    
    // SchoolInfoData 와 같은 방식: Swift 쪽 init 이 있어야 @Persisted 기본값이 초기화됩니다.
    init() {}
}
