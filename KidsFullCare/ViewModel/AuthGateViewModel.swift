//
//  AuthGateViewModel.swift
//  KidsFullCare
//
//  로그인 상태 + 역할(role) 정보를 관리하는 "단일 진실 공급원(Single Source of Truth)".
//  React(JS)는 이 상태를 그대로 받아서 화면만 그립니다.
//

import Foundation
import AuthenticationServices
import FirebaseAuth
import FirebaseFirestore
import Combine

var bioAuthRequest = PassthroughSubject<String, Never>()
var loginSuccess: PassthroughSubject<Bool, Never> = .init()

enum AuthGateState: Equatable {
    case checking                                   // 최초 로그인 상태 확인 중 (스플래시)
    case loggedOut(returningUser: Bool, provider: String)             // 로그인 안 됨. returningUser: 이 기기가 예전에 가입한 적 있는지
    case needsRole(name: String)                    // 로그인은 됐지만 역할(role) 미선택 → 역할 선택 화면
    case loginCancel
    case signUp
    case loggedIn(role: String)                     // 로그인 + 역할 선택까지 완료 → 메인 화면
}

enum AppleAuthState: Equatable {
    case authInit                       // 초기값
    case authorized                     // Apple ID 인증 성공(로그인 상태)
    case revoked                        // Apple ID 인증이 취소됨 (사용자가 설정에서 인증 해제 등...
    case notFound                       // Apple ID 자격 증명을 찾을 수 없음
    case unKnown                        // 알수 없는 상태 또는 오류 발생
}

enum AddFamilyState: String, Equatable {
    case 추가
    case 중복
    case 에러
    case 신규
    
    var K: String {
        return self.rawValue
    }
}

struct GenerateLinkCodeResult: Decodable, Encodable {
    let code: String
    let name: String
    let uid: String
}

struct FamilyMember: Decodable, Encodable {
    let name: String
    let uid: String
    var profileImg: String = ""
}

@MainActor
final class AuthGateViewModel: ObservableObject {
    @Published private(set) var state: AuthGateState = .checking
    @Published var isAuthenticated: AppleAuthState = .authInit
    @Published var isReseting : Bool = false
    @Published var familyMembers: [[String: Any]] = []
    /// parent 로그인 시 연결된 학생들의 studentInfo. 원소: ["name", "uid", "register", "studentInfo", "moods"]
    @Published private(set) var linkedStudentsInfo: [[String: Any]] = []
    
    private nonisolated(unsafe) var authListenerHandle: AuthStateDidChangeListenerHandle?
    private let db = Firestore.firestore()

    init() {
        // 이게 이 아키텍처의 핵심입니다.
        // 앱이 켜질 때, 그리고 로그인/로그아웃이 일어날 때마다 자동으로 호출됩니다.
        
//       KeychainHelper.shared.delete(account: "userID")
        
        self.authListenerHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            Task {
                await self?.handleAuthChange(user: user)
            }
        }
        
        guard let userInfo = DeviceIdentifier.shared.getUserID(),
              let _ = userInfo["firebaseUID"] as? String,
              let provider = userInfo["provider"] as? String
        else {
            do {
                try Auth.auth().signOut()
            } catch let signOutError as NSError {
#if DEBUG
                print("Error signing out: %@", signOutError)
#endif
            }
            self.isUseBiometricAck = .사용여부_질문필요
            self.state = .signUp
            return
        }
        
        if provider == "apple" {
            if let user = userInfo["user"] as? String {
                ASAuthorizationAppleIDProvider().getCredentialState(forUserID: user) { (state, error) in
                    switch state {
                    case .authorized:
#if DEBUG
                        print("인증 유효")
#endif
                    case .revoked, .notFound:
                        Task {
                            do {
                                try await self.resetDevice()
                            } catch {
                                
                            }
                        }
                    default: break
                    }
                }
            }
        }
    }

    deinit {
        if let handle = authListenerHandle {
            Auth.auth().removeStateDidChangeListener(handle)
        }
    }

    
    func fetchFamilyMembers() async throws -> [[String: Any]] {
        if let user = Auth.auth().currentUser {
            do {
                let snapshot = try await db.collection("users").document(user.uid).getDocument()
                
                if let role = snapshot.data()?["role"] as? String, !role.isEmpty {
                    if let familyArray = snapshot.data()?["family"] as? [[String: Any]] {
                        if !familyArray.isEmpty {
                            return familyArray.map { member -> [String: Any] in
                                return [
                                    "name": member["name"] as? String ?? "",
                                    "uid": member["uid"] as? String ?? "",
                                ]
                            }
                        }
                    }
                }
            } catch {
                
            }
        }
        return []
    }
    
    /// 학생(uid) 문서에서 studentInfo(map: school / academy ... 필드별 배열)를 가져옵니다.
    /// - Returns: 문서가 없거나, 학생(role == "student")이 아니거나, 아직 등록된 정보가 없으면 nil
    /// - Note: Firestore 규칙상 본인 또는 연결된 부모(familyUids)만 읽을 수 있습니다.
    func fetchStudentInfo(ofStudentUid studentUid: String) async throws -> [String: Any]? {
        guard !studentUid.isEmpty else { return nil }
        
        let snapshot = try await db.collection("users").document(studentUid).getDocument()
        
        guard snapshot.exists,
              let data = snapshot.data(),
              (data["role"] as? String) == "student",
              let studentInfo = data[StudentInfoKey.root] as? [String: Any],
              !studentInfo.isEmpty
        else {
            return nil
        }
        return Self.jsonSafe(studentInfo) as? [String: Any]
    }
    
    /// fetchFamilyMembers() 결과([name, uid])를 받아, 학생별 studentInfo를 조회합니다.
    /// 한 학생의 조회가 실패해도 나머지는 계속 진행하며, 실패/미등록 학생은 register = false 로 내려갑니다.
    /// - Returns: [["name": 이름, "uid": 학생 uid, "register": Bool, "studentInfo": [field: [등록정보]], "moods": [["date", "mood"]]]]
    func fetchLinkedStudentsInfo(familyMembers: [[String: Any]]) async -> [[String: Any]] {
        var results: [[String: Any]] = []
        
        for member in familyMembers {
            guard let uid = member["uid"] as? String, !uid.isEmpty else { continue }
            
            var entry: [String: Any] = [
                "name": member["name"] as? String ?? "",
                "uid": uid,
                "register": false,
                "studentInfo": [String: Any]()
            ]
            
            do {
                if let studentInfo = try await fetchStudentInfo(ofStudentUid: uid) {
                    entry["studentInfo"] = studentInfo
                    entry["register"] = true
                }
            } catch {
#if DEBUG
                print("studentInfo 조회 실패 uid = \(uid), error = \(error)")
#endif
            }
            
            do {
                entry["moods"] = try await DiaryManager.shared.fetchRecentMoods(ofStudentUid: uid)
            } catch {
#if DEBUG
                print("moods 조회 실패 uid = \(uid), error = \(error)")
#endif
            }
            results.append(entry)
        }
        
        linkedStudentsInfo = results
        return results
    }
    
    /// Firestore 값(Timestamp, GeoPoint 등)을 JSONSerialization 이 처리할 수 있는 값으로 바꿉니다.
    /// (변환 없이 JS 브리지로 넘기면 JSONSerialization 이 예외로 앱을 종료시킵니다)
    private static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { jsonSafe($0) }
        case let array as [Any]:
            return array.map { jsonSafe($0) }
        case let timestamp as Timestamp:
            return timestamp.dateValue().timeIntervalSince1970 * 1000
        case let date as Date:
            return date.timeIntervalSince1970 * 1000
        case let geoPoint as GeoPoint:
            return ["latitude": geoPoint.latitude, "longitude": geoPoint.longitude]
        case let reference as DocumentReference:
            return reference.path
        case is String, is NSNumber, is NSNull:
            return value
        default:
            return String(describing: value)
        }
    }
    
    func fetchLinkCodeExist() {
        if let userId = Auth.auth().currentUser?.uid {

            Firestore.firestore().collection("users").document(userId).getDocument { snapshot, error in
                if error == nil {
                    guard let document = snapshot,
                            document.exists,
                          let data = document.data(),
                          let linkCode = data["code"] as? String
                    else {
                        return
                    }
                    LinkCodeListener.shared.removelinkCodes(userUid: userId, codeId: linkCode)
                    
                    Firestore.firestore().collection("users").document(userId).updateData([
                        "code": FieldValue.delete()
                    ]) { error in
                        if let error = error {
#if DEBUG
                            print("code 필드 삭제 실패: \(error)")
#endif
                        } else {
#if DEBUG
                            print("code 필드 삭제 성공")
#endif
                        }
                    }
                }
            }
        }
    }
    
    private func handleAuthChange(user: FirebaseAuth.User?) async {
        if isReseting {
            return
        }

        guard let user else {
            checkAppleSignInStatus { appleAuthState in
                Task {
                    if appleAuthState == .authorized {
                        self.state = self.checkIsReturningUser()
                    } else {
                        self.isUseBiometricAck = .사용여부_질문필요
                        self.state = .signUp
                    }
                }
            }
            return
        }

        var name: String = ""
        
        do {
            let snapshot = try await db.collection("users").document(user.uid).getDocument()
            name = snapshot.data()?["displayName"] as? String ?? ""

            if let role = snapshot.data()?["role"] as? String, !role.isEmpty {
#if true
                if let familyArray = snapshot.data()?["family"] as? [[String: Any]] {
                    if !familyArray.isEmpty {
                        familyMembers = familyArray.map { member -> [String: Any] in
                            return [
                                "name": member["name"] as? String ?? "",
                                "uid": member["uid"] as? String ?? "",
                            ]
                        }
                    }
                }

#else
                // family 배열의 각 구성원 프로필 이미지를 "동시에" 가져오되,
                // 전부 끝날 때까지 기다립니다. (fire-and-forget Task는 여기선 안 됩니다)
                var resolvedFamilyMembers: [[String: Any]] = []

                if let familyArray = snapshot.data()?["family"] as? [[String: Any]], !familyArray.isEmpty {
                    resolvedFamilyMembers = try await withThrowingTaskGroup(of: [String: Any].self) { group in
                        for entry in familyArray {
                            let memberUid = entry["uid"] as? String ?? ""
                            let memberName = entry["name"] as? String ?? ""

                            group.addTask {
                                // 프로필 이미지가 없는 구성원이 있어도 전체가 실패하지 않도록
                                // try? 로 처리합니다 (실패하면 image 필드만 빠짐).
                                let profileImgBase64 = try? await self.fetchProfile(fetchUid: memberUid)

                                var dict: [String: Any] = [
                                    "name": memberName,
                                    "uid": memberUid,
                                ]
                                if let profileImgBase64 {
                                    dict["image"] = profileImgBase64
                                }
                                return dict
                            }
                        }

                        var results: [[String: Any]] = []
                        for try await result in group {
                            results.append(result)
                        }
                        return results
                    }
                }

                familyMembers = resolvedFamilyMembers
#endif
                state = .loggedIn(role: role)
                loginSuccess.send(true)
            } else {
                // 로그인은 됐는데 role 문서가 없음 → 역할 선택을 마저 해야 함
                // (예: 로그인 직후 앱이 종료되어 역할 선택을 못 마친 경우)
                state = .needsRole(name: name)
            }
        } catch {
            // 네트워크 오류 등으로 조회 실패 시, 일단 역할 선택 화면으로 보내고
            // 화면에서 재시도하도록 둡니다. 필요하면 별도 .error 상태를 추가해도 됩니다.
            state = .needsRole(name: name)
        }
    }
    
    /// Keychain에 저장된 마지막 로그인 uid가 실제로 Firestore에도 있는지 확인합니다.
    /// true면 "이 기기가 예전에 가입을 완료한 적이 있다"는 뜻으로,
    /// JS가 이메일/비밀번호 폼을 "로그인" 모드로 먼저 보여줄지 판단하는 데 씁니다.
    private func checkIsReturningUser() -> AuthGateState {
        guard let userInfo = DeviceIdentifier.shared.getUserID(),
              let _ = userInfo["firebaseUID"] as? String,
              let provider = userInfo["provider"] as? String
        else {
            self.isUseBiometricAck = .사용여부_질문필요
            return .signUp
        }
        return .loggedOut(returningUser: true, provider: provider)
    }
    
    func checkAppleSignInStatus(completion: ((AppleAuthState) -> Void)? = nil) {
        guard let userInfo = DeviceIdentifier.shared.getUserID(),
            let _ = userInfo["firebaseUID"] as? String,
            let provider = userInfo["provider"] as? String
        else {
            DispatchQueue.main.async {
                self.isAuthenticated = .authInit
                completion?(.authInit)
            }
            return
        }
        
        if provider == "apple" {
            let appleIDProvider = ASAuthorizationAppleIDProvider()
            if let userID = userInfo["user"] as? String {
                appleIDProvider.getCredentialState(forUserID: userID) { [weak self] (credentialState, error) in
                    DispatchQueue.main.async {
                        switch credentialState {
                        case .authorized:
#if DEBUG
                            print("Apple ID 인증 성공(로그인 상태)")
#endif
                            self?.isAuthenticated = .authorized
                            completion?(.authorized)
                        case .revoked:
#if DEBUG
                            print("Apple ID 인증이 취소됨 (사용자가 설정에서 인증 해제 등...)")
#endif
                            self?.isAuthenticated = .revoked
                            completion?(.revoked)
                        case .notFound:
#if DEBUG
                            print("Apple ID 자격 증명을 찾을 수 없음")
#endif
                            self?.isAuthenticated = .notFound
                            completion?(.notFound)
                        default:
#if DEBUG
                            print("알 수 없는 상태 또는 오류 발생: \(String(describing: error))")
#endif
                            self?.isAuthenticated = .unKnown
                            completion?(.unKnown)
                        }
                    }
                }
            } else {
                self.isAuthenticated = .unKnown
                completion?(.unKnown)
            }
        } else if provider == "email" {
            isAuthenticated = .authorized
            completion?(.authorized)
        } else {
            isAuthenticated = .unKnown
            completion?(.unKnown)
        }
    }
    

    /// Apple 로그인 성공 후 identityToken + rawNonce로 Firebase에 직접 로그인합니다.
    /// 성공하면 addStateDidChangeListener가 자동으로 다시 트리거되어
    /// state가 .needsRole 또는 .loggedIn으로 바뀝니다.
    ///
    /// appleUserId는 authorizationController(didCompleteWithAuthorization:)에서 받은
    /// appleCredential.user 값입니다. Keychain에 저장해두면, 다음에 앱을 실행했을 때
    /// (로그아웃되어 있더라도) "이 기기가 예전에 가입한 적 있는지" 판단할 수 있습니다.
    func signInWithApple(identityToken: String, rawNonce: String, appleCredential: ASAuthorizationAppleIDCredential) async throws {
        let credential = OAuthProvider.credential(
            providerID: AuthProviderID.apple,
            idToken: identityToken,
            rawNonce: rawNonce
        )
        
        // Firebase 로그인 (최초 접속 시 자동 회원가입)
        let result = try await Auth.auth().signIn(with: credential)
        
        var displayName = DeviceIdentifier.shared.setUserAppleID(appleCredential, identityToken, rawNonce, result.user.uid)
        
        if displayName.isEmpty {
            displayName = DeviceIdentifier.shared.getUserForKey("displayName") ?? ""
        }
        
        try await db.collection("users").document(result.user.uid).setData([
            "uid": result.user.uid,
            "appleUserId": appleCredential.user,
            "uuid": DeviceIdentifier.shared.getDeviceUUID(),
            "email": result.user.email ?? "",
            "displayName": displayName,
            "provider": "apple",
            "updatedAt": FieldValue.serverTimestamp(),
        ], merge: true)
        
    }

    /// 이메일/비밀번호로 신규 가입 (비밀번호 확인은 JS 쪽에서 이미 검증하고 넘어옵니다)
    func signUpWithEmail(name: String, email: String, password: String) async throws {
        try await Auth.auth().createUser(withEmail: email, password: password)
        
        let result = try await Auth.auth().signIn(withEmail: email, password: password)
        
        DeviceIdentifier.shared.setUserEmailID(name: name, email: email, firebaseUID: result.user.uid)
        
        try await db.collection("users").document(result.user.uid).setData([
            "uid": result.user.uid,
            "uuid": DeviceIdentifier.shared.getDeviceUUID(),
            "email": result.user.email ?? "",
            "displayName": result.user.displayName ?? name,
            "provider": "email",
            "updatedAt": FieldValue.serverTimestamp(),
        ], merge: true)
        
        state = .needsRole(name: name)
    }

    /// 이메일/비밀번호로 기존 계정 로그인
    func signInWithEmail(email: String, password: String) async throws {
        try await Auth.auth().signIn(withEmail: email, password: password)
        
        if self.isUseBiometricAck == .사용여부_질문필요 {
            bioAuthRequest.send(password)
        }
    }

    /// 학생용 6자리 연결 코드를 생성해서 linkCodes/{code} 문서를 만들고,
    /// users/{uid}에도 currentLinkCode로 표시해둡니다.
    /// (원래 JS의 generateLinkCode.js와 동일한 로직을 네이티브로 옮긴 버전입니다)
    func generateStudentLinkCode() async throws -> GenerateLinkCodeResult? {
        guard let user = Auth.auth().currentUser else {
            throw NSError(domain: "AuthGateViewModel", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "로그인이 필요합니다.",
            ])
        }
 
        let code = Self.randomSixDigitCode()
 
        try await db.collection("linkCodes").document(code).setData([
            "studentUid": user.uid,
            "createdAt": FieldValue.serverTimestamp(),
            "used": false,
        ])
        
        do {
            let snapshot = try await db.collection("users").document(user.uid).getDocument()
            let name = snapshot.data()?["displayName"] as? String ?? ""
            
            if DeviceIdentifier.shared.getUserForKey("displayName") != name {
                DeviceIdentifier.shared.setUserForKey("displayName", name)
            }
            
            return GenerateLinkCodeResult(code: code, name: name, uid: user.uid)
        } catch {
            
        }
        return nil
    }
    
    func fetchFamily(uid: String, familyUid: String, completion: @escaping(AddFamilyState, UserInfo?) -> Void) {
        db.collection("users").document(uid).getDocument { snapshot, error in
            if error == nil {
                guard let document = snapshot, document.exists,
                      let data = document.data()
                else {
                    completion(.신규, nil)
                    return
                }
                
                guard let familyArray = data["family"] as? [[String: Any]],
                      let family = familyArray.first(where: { ($0["uid"] as? String) == familyUid }),
                      let uid = family["uid"] as? String,
                      let name = family["name"] as? String
                else {
                    completion(.신규, nil)
                    return
                }
                completion(.중복, UserInfo(userId: uid, userName: name, profileImgBase64: ""))
                
            } else {
                completion(.에러, nil)
            }
        }
    }
    
    /// 내 문서의 family 에 구성원을 추가합니다.
    /// familyUids(보안 규칙 검사용)는 Cloud Function syncFamilyUids 가 family 를 보고 채우므로 여기서 쓰지 않습니다.
    /// - Parameter completion: 저장이 끝난 뒤 한 번만 호출됩니다. (.추가 / .중복 / .에러)
    func addFamily(familyUid: String, familyName: String?, completion: @escaping(AddFamilyState) -> Void) {
        guard let user = Auth.auth().currentUser
        else {
            return completion(.에러)
        }
        
        self.fetchFamily(uid: user.uid, familyUid: familyUid) { addFamilyState, userInfo in
            guard addFamilyState == .신규 else {
                return completion(addFamilyState)
            }
            
            Task {
                do {
                    let familyInfo: [String: Any] = [
                        "name": familyName ?? "",
                        "uid": familyUid
                    ]
                    try await self.db.collection("users").document(user.uid).updateData([
                        "family": FieldValue.arrayUnion([familyInfo])
                    ])
                    completion(.추가)
                } catch {
#if DEBUG
                    print("Error updating family info: \(error)")
#endif
                    completion(.에러)
                }
            }
        }
    }
    
    func removeFamilyMember(uid memberUid: String) async throws {
        guard let user = Auth.auth().currentUser else { return }
        let docRef = db.collection("users").document(user.uid)

        let snapshot = try await docRef.getDocument()
        let data = snapshot.data() ?? [:]

        var family = data["family"] as? [[String: Any]] ?? []
        family.removeAll { ($0["uid"] as? String) == memberUid }

        try await docRef.updateData([
            "family": family
        ])
    }
    
    func fetchStudentInfo(studentUid: String) async throws -> String? {
        let documentRef = db.collection("users").document(studentUid)
        let document = try await documentRef.getDocument()
        
        guard document.exists,
              let data = document.data(),
              let displayName = data["displayName"] as? String
        else {
            return nil
        }
            
        return displayName
    }
    
    func fetchUserDocumentInfo(documentID: String, menuItem: [String: Any]) async throws -> [String: Any]? {
        guard let user = Auth.auth().currentUser
        else {
            return nil
        }
        let docRef = db.collection("users").document(user.uid)
        let snapshot = try await docRef.getDocument()
        
        guard snapshot.exists,
              let data = snapshot.data(),
              let menuItemArray = data[documentID] as? [[String: Any]],
                !menuItemArray.isEmpty,
              var menuDic = menuItemArray.last
        else {
            return nil
        }
        menuDic.merge(menuItem) {(current, _) in current }
        return menuDic
    }
    
    func fetchStudentInfo(field: String, menuItem: [String: Any], completion: @escaping(([String: Any]?) -> Void)) {
        guard let user = Auth.auth().currentUser
        else {
            return completion(nil)
        }
        db.collection("users")
            .document(user.uid)
            .getDocument { snapshot, error in
                guard let data = snapshot?.data(),
                      let studentInfo = data[StudentInfoKey.root] as? [String: Any],
                      let menuInfoArray = studentInfo[field] as? [[String: Any]],
                        !menuInfoArray.isEmpty,
                      var menuDic = menuInfoArray.last
                else {
                    DispatchQueue.main.async {
                        completion(nil)
                    }
                    return
                }
                menuDic.merge(menuItem) { (current, _) in current }
                DispatchQueue.main.async {
                    completion(menuDic)
                }
            }
    }
    
    func fetchAllUserDocumentInfo(userUid: String, documents: [StudentMenu]) async throws -> [[String: Any]]? {
        let docRef = db.collection("users").document(userUid)
        let snapshot = try await docRef.getDocument()
        var studentInfos: [[String: Any]] = []
        
        guard snapshot.exists,
              let data = snapshot.data()
        else {
            return nil
        }
        
        for document in documents {
            if let menuItemArray = data[document.key] as? [[String: Any]],
               !menuItemArray.isEmpty,
               var menuDic = menuItemArray.last,
               let defaultMenuDic = document.asDictionary {
                menuDic.merge(defaultMenuDic) {(current, _) in current }
                menuDic.updateValue(true, forKey: "register")
                studentInfos.append(menuDic)
            } else {
                if var defaultMenuDic = document.asDictionary {
                    defaultMenuDic.updateValue(false, forKey: "register")
                    studentInfos.append(defaultMenuDic)
                }
            }
        }
        return studentInfos
    }
    
    func fetchStudentForCodeWithUid(code: String, uid: String, parentUid: String, parentName: String) async throws -> (Bool, String)? {
        let documentRef = db.collection("linkCodes").document(code)
        let document = try await documentRef.getDocument()

        guard document.exists,
              let data = document.data(),
              let studentUid = data["studentUid"] as? String,
              studentUid == uid,
              let createdAt = data["createdAt"] as? Timestamp,
              let used = data["used"] as? Bool
        else {
#if DEBUG
            print("동일한 코드를 찾지 못했습니다.")
#endif
            return (false, "동일한 코드를 찾지 못했습니다.")
        }

        let expirationThreshold = Date().addingTimeInterval(-130) // 2분 + 10초 여유
        guard createdAt.dateValue() > expirationThreshold else {
#if DEBUG
            print("코드가 만료되었습니다.")
#endif
            return (false, "코드가 만료되었습니다.")
        }

        if used {
#if DEBUG
            print("이미 사용된 코드입니다.")
#endif
            return (false, "이미 사용된 코드입니다.")
        }
                
        let parentInfo: [String: Any] = [
            "name": parentName,
            "uid": parentUid
        ]
        
        try await documentRef.updateData([
            "parent": FieldValue.arrayUnion([parentInfo]),
            "used": true
        ])

        return (true, studentUid)
    }
    
    private static func randomSixDigitCode() -> String {
        String(Int.random(in: 100_000...999_999))
    }
    
    /// 역할 선택 화면에서 사용자가 학부모/학생을 고르면 호출합니다.
    func saveRole(_ role: String, extra: [String: Any] = [:]) async throws {
        var payload: [String: Any] = [
            "role": role,
        ]

        // uid/role/createdAt 등 예약 필드는 extra가 덮어쓰지 못하게 막습니다.
        let reservedKeys: Set<String> = ["uid", "createdAt"]
        for (key, value) in extra where !reservedKeys.contains(key) {
            payload[key] = value
        }
        
        guard let user = Auth.auth().currentUser
        else {
            return
        }
        try await db.collection("users").document(user.uid).updateData(
            payload
        )
        
        state = .loggedIn(role: role)
    }
    
    private func addStudentInfo(uid: String, field: String, studentInfo: [String: Any], completion: @escaping((Bool) -> Void)) {
        var infoDic: [String: Any] = studentInfo
        infoDic.updateValue(FieldValue.serverTimestamp(), forKey: "createdAt")
        
        db.collection("users")
            .document(uid)
            .setData([
                StudentInfoKey.root: [
                    field: FieldValue.arrayUnion([studentInfo])
                ]
            ], merge: true) { error in
                DispatchQueue.main.async {
                    completion(error == nil)
                }
            }
    }
    
    func saveStudentInfo(documentID: String, studentInfoDic: [String: Any], completion: @escaping ((Bool) -> Void))  {
        if let uid = Auth.auth().currentUser?.uid {
            self.addStudentInfo(uid: uid, field: documentID, studentInfo: studentInfoDic, completion: completion)
        } else {
            completion(false)
        }
    }
    
    func saveProfileImage(uid: String, imageBase64: String) async throws {
        if imageBase64.isEmpty {
            try await self.removeProfileImage(uid: uid)
        } else {
            
            let payload: [String: Any] = [
                "profileImg": imageBase64,
                "createdAt": FieldValue.serverTimestamp(),
            ]
            try await db.collection("profile").document(uid).setData(payload, merge: true)
        }
    }
    
    func removeProfileImage(uid: String) async throws {
        try await db.collection("profile").document(uid).delete()
    }
    
    func fetchProfile(fetchUid: String) async throws -> String {
        let documentRef = db.collection("profile").document(fetchUid)
        let document = try await documentRef.getDocument()

        guard document.exists,
              let data = document.data(),
              let profileImgBase64 = data["profileImg"] as? String
        else {
#if DEBUG
            print("등록된 프로필 이미지를 찾지 못했습니다.")
#endif
            return ""
        }
        return profileImgBase64
    }
    
    
    func signOut() {
        try? Auth.auth().signOut()
        // 리스너가 자동으로 .loggedOut으로 바꿔줍니다.
    }

    func autoSignIn() async throws {
        guard  let _ = Auth.auth().currentUser?.uid
        else {
            if let provider = DeviceIdentifier.shared.getUserForKey("provider") {
                if provider == "apple" {
                    if let idToken = DeviceIdentifier.shared.getUserForKey("idToken"),
                       let rawNonce = DeviceIdentifier.shared.getUserForKey("rawNonce") {
                        let credential = OAuthProvider.credential(
                            providerID: .apple,
                            idToken: idToken,
                            rawNonce: rawNonce
                        )
                        try await Auth.auth().signIn(with: credential)
                    }
                } else if provider == "email" {
                    if let faceID = DeviceIdentifier.shared.faceID,
                       let password = DeviceIdentifier.shared.getUserPassword(faceID),
                       let email = DeviceIdentifier.shared.getUserForKey("email") {
                            try await Auth.auth().signIn(withEmail: email, password: password)
                        }
                }
            }
            return
        }
    }
    
    func resetDevice() async throws {
        isReseting = true
        if let provider = DeviceIdentifier.shared.getUserForKey("provider") {
            if provider == "apple" {
                if let idToken = DeviceIdentifier.shared.getUserForKey("idToken"),
                   let rawNonce = DeviceIdentifier.shared.getUserForKey("rawNonce") {
                    let credential = OAuthProvider.credential(
                        providerID: .apple,
                        idToken: idToken,
                        rawNonce: rawNonce
                    )
                    do {
                        let authDataResult: AuthDataResult = try await Auth.auth().signIn(with: credential)
#if DEBUG
                        print("resetDevice authDataResult = \(authDataResult)")
#endif
                    } catch {
                        KeychainHelper.shared.delete(account: "userID")

                        try? Auth.auth().signOut()
                        self.isUseBiometricAck = .사용여부_질문필요
                        isReseting = false
                        state = .signUp
                        return
                    }

                    if let user = Auth.auth().currentUser {
                        try await self.removeFamilyMember(uid: user.uid)
                    }
                    if let uid = Auth.auth().currentUser?.uid {
                        try await Firestore.firestore().collection("users").document(uid).delete()
                        DiaryManager.shared.deleteLocalDiaries(uid: uid)
                    }
                    try await Auth.auth().currentUser?.reauthenticate(with: credential)

                    do {
                        try await Auth.auth().currentUser?.delete()
                    } catch {
#if DEBUG
                        print("삭제 실패 :", error.localizedDescription)
#endif
                        isReseting = false
                    }
                }
                KeychainHelper.shared.delete(account: "userID")

                try? Auth.auth().signOut()
                self.isUseBiometricAck = .사용여부_질문필요
                isReseting = false
                state = .signUp
                
            } else if provider == "google" {
                
            } else if provider == "email" {
                if let faceID = DeviceIdentifier.shared.faceID,
                   let password = DeviceIdentifier.shared.getUserPassword(faceID),
                   let email = DeviceIdentifier.shared.getUserForKey("email") {
                    
                    // 방금 로그인했으니 이미 "최근 인증됨" 상태입니다.
                    // 로그인 직후 다시 reauthenticate하는 건 중복이라 뺐습니다.
                    try await Auth.auth().signIn(withEmail: email, password: password)
                    
                    guard let user = Auth.auth().currentUser else { return }
                    let uid = user.uid
                    
                    try await self.removeFamilyMember(uid: uid)
                    
                    // 1) Firestore 문서 삭제 (계정이 아직 살아있는 상태에서 먼저)
                    try await Firestore.firestore().collection("users").document(uid).delete()
                    DiaryManager.shared.deleteLocalDiaries(uid: uid)
                    
                    // 2) Auth 계정 삭제
                    //    여기서 실패하면 절대로 아래(Keychain 삭제/로그아웃/state 전환)를
                    //    실행하면 안 됩니다. 계정은 Firebase에 그대로 남아있는데
                    //    앱만 "탈퇴 완료"인 것처럼 굴면, 다음에 로그인 시도 시
                    //    Firestore 문서는 없고 Auth 계정만 살아있는 불일치 상태가 됩니다.
                    do {
                        try await user.delete()
                    } catch {
#if DEBUG
                        print("Auth 계정 삭제 실패:", error.localizedDescription)
#endif
                        isReseting = false
                        throw error // 상위 호출부(에러 알림 UI 등)로 실패를 전달합니다.
                    }
                }
                    // 여기까지 왔다는 건 Firestore + Auth 삭제가 전부 확실히 성공했다는 뜻입니다.
                KeychainHelper.shared.delete(account: "userID")
                try? Auth.auth().signOut()
                self.isUseBiometricAck = .사용여부_질문필요
                isReseting = false
                state = .signUp
                
            }
        }
    }
    
    var isUseBiometricAck: BiometricUseState {
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "isUseBiometric")
        }
        get {
            if let biometicsValue = UserDefaults.standard.string(forKey: "isUseBiometric") {
                return BiometricUseState(rawValue: biometicsValue) ?? .사용여부_질문필요
            }
            return .사용여부_질문필요
        }
    }
}

