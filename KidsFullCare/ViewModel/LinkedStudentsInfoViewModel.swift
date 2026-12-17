//
//  LinkedStudentsInfoViewModel.swift
//  KidsFullCare
//
//  Created by najak on 9/27/26.
//

import FirebaseFirestore
import Combine


@MainActor
final class LinkedStudentsInfoViewModel: ObservableObject {
    @Published var schoolInfoByStudent: [String: StudentInfo] = [:]
    @Published var newlyRegisteredStudentUid: String? // 신규 등록 알림용

    private var initialLoaded = Set<String>()
    
    private var listeners: [ListenerRegistration] = []
    private let db = Firestore.firestore()

    func start(forParentUid parentUid: String) {
        stop() // 기존 리스너 정리 후 재시작

        db.collection("users").document(parentUid)
            .getDocument { [weak self] snapshot, error in
                guard let self else { return }
                guard let data = snapshot?.data(),
                      let familyRaw = data["family"] as? [[String: Any]] else { return }

                let family = familyRaw.compactMap { dict -> FamilyMember? in
                    guard let name = dict["name"] as? String,
                          let uid = dict["uid"] as? String else { return nil }
                    return FamilyMember(name: name, uid: uid)
                }

                Task { @MainActor in
                    for member in family {
                        self.attachListener(studentUid: member.uid)
                    }
                }
            }
    }

    private func attachListener(studentUid: String) {
        let ref = db.collection("users").document(studentUid)


        let listener = ref.addSnapshotListener { [weak self] snapshot, error in
            if let error {
#if DEBUG
                print("StudentInfo 구독 실패 =\(error.localizedDescription)")
#endif
                return
            }
            
            guard let snapshot, snapshot.exists
            else {
                self?.schoolInfoByStudent[studentUid] = nil
                return
            }

            do {
                let doc = try snapshot.data(as: StudentDocument.self)
                if let studentInfo = doc.studentInfo {
                    // 디코딩 성공 후
                    let isFirst = !(self?.initialLoaded.contains(studentUid) ?? false)
                    self?.initialLoaded.insert(studentUid)
                    let existedBefore = self?.schoolInfoByStudent[studentUid] != nil
                //    self.schoolInfoByStudent[studentUid] = school
                //    if !isFirst, !existedBefore, school != nil {
                //        self.newlyRegisteredStudentUid = studentUid
                //    }
                }
            } catch {
#if DEBUG
                print("StudentDocument Decoding 실패 : \(error)")
#endif
            }
        }

        listeners.append(listener)
    }

    func stop() {
        listeners.forEach { $0.remove() }
        listeners.removeAll()
        initialLoaded.removeAll()
    }

    deinit {
        listeners.forEach { $0.remove() }
    }
}
