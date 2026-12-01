import Foundation

/// Import/export connection profiles as JSON with strict security validation.
struct ProfileImportExport {
    
    // MARK: - Security Limits
    
    /// Maximum import file size: 1 MB
    static let maxImportFileSize: Int = 1_024 * 1024
    
    /// Maximum profiles per import: 500
    static let maxProfilesPerImport: Int = 500
    
    // MARK: - Errors
    
    enum ImportError: Error, LocalizedError, Equatable {
        case fileTooLarge(size: Int)
        case tooManyProfiles(count: Int)
        case invalidJSON(String)
        case invalidVersion(Int)
        case invalidProfileData(index: Int, reason: String)
        case validationFailed(index: Int, reason: String)
        
        var errorDescription: String? {
            switch self {
            case .fileTooLarge(let size):
                return "Import file too large (\(size) bytes). Maximum: \(maxImportFileSize) bytes (1 MB)"
            case .tooManyProfiles(let count):
                return "Too many profiles (\(count)). Maximum: \(maxProfilesPerImport) profiles per import"
            case .invalidJSON(let reason):
                return "Invalid JSON format: \(reason)"
            case .invalidVersion(let version):
                return "Unsupported import format version: \(version)"
            case .invalidProfileData(let index, let reason):
                return "Profile #\(index + 1): Invalid data - \(reason)"
            case .validationFailed(let index, let reason):
                return "Profile #\(index + 1): Validation failed - \(reason)"
            }
        }
    }

    // MARK: - Data Transfer Object

    struct ProfileDTO: Codable {
        let id: String?
        let name: String
        let protocolType: String
        let host: String
        let port: Int
        let username: String
        let domain: String
        let notes: String
        let tags: [String]
        let isFavorite: Bool
        let connectOnOpen: Bool
        let sshKeyPath: String?

        // Strict decoding - reject unknown fields
        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, name, protocolType, host, port, username, domain
            case notes, tags, isFavorite, connectOnOpen, sshKeyPath
        }

        private struct AnyCodingKey: CodingKey {
            var stringValue: String
            var intValue: Int?

            init?(stringValue: String) {
                self.stringValue = stringValue
                self.intValue = nil
            }

            init?(intValue: Int) {
                self.stringValue = "\(intValue)"
                self.intValue = intValue
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
            let knownKeys = Set(CodingKeys.allCases.map(\.stringValue))
            for key in rawContainer.allKeys {
                if !knownKeys.contains(key.stringValue) {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: decoder.codingPath,
                            debugDescription: "Unknown key '\(key.stringValue)' not allowed"
                        )
                    )
                }
            }

            // Optional so exports made before this field existed still
            // import; missing (or explicitly null) means "generate a fresh
            // UUID" (see toProfile(at:)). A present-but-malformed id is
            // caught there too, alongside the file's other field validation.
            self.id = try container.decodeIfPresent(String.self, forKey: .id)
            self.name = try container.decode(String.self, forKey: .name)
            self.protocolType = try container.decode(String.self, forKey: .protocolType)
            self.host = try container.decode(String.self, forKey: .host)
            self.port = try container.decode(Int.self, forKey: .port)
            self.username = try container.decode(String.self, forKey: .username)
            self.domain = try container.decode(String.self, forKey: .domain)
            self.notes = try container.decode(String.self, forKey: .notes)
            self.tags = try container.decode([String].self, forKey: .tags)
            self.isFavorite = try container.decode(Bool.self, forKey: .isFavorite)
            self.connectOnOpen = try container.decode(Bool.self, forKey: .connectOnOpen)
            self.sshKeyPath = try container.decodeIfPresent(String.self, forKey: .sshKeyPath)
        }

        init(from profile: ConnectionProfile) {
            self.id = profile.id.uuidString
            self.name = profile.name
            self.protocolType = profile.protocolRawValue
            self.host = profile.host
            self.port = profile.port
            self.username = profile.username
            self.domain = profile.domain
            self.notes = profile.notes
            self.tags = profile.tags
            self.isFavorite = profile.isFavorite
            self.connectOnOpen = profile.connectOnOpen
            self.sshKeyPath = profile.sshKeyPath.isEmpty ? nil : profile.sshKeyPath
        }
        
        /// Validate and convert to ConnectionProfile
        func toProfile(at index: Int) throws -> ConnectionProfile {
            // Resolve id: missing means a legacy export (or one without an
            // id at all) and gets a fresh UUID, same as before this field
            // existed. A present id must be a well-formed UUID string; a
            // malformed one is rejected here like any other invalid field
            // rather than silently replaced, so a corrupted export doesn't
            // masquerade as a clean import.
            let profileId: UUID
            if let id {
                guard let parsed = UUID(uuidString: id) else {
                    throw ImportError.invalidProfileData(index: index, reason: "Invalid id '\(id)'")
                }
                profileId = parsed
            } else {
                profileId = UUID()
            }

            // Validate protocol enum
            guard let proto = ProtocolType(rawValue: protocolType) else {
                throw ImportError.invalidProfileData(index: index, reason: "Invalid protocol '\(protocolType)'. Must be SSH, VNC, or RDP")
            }

            // Delegate field validation to ProfileValidator so direct callers of
            // importProfiles(from:) enforce the same security checks (control
            // characters in names, link-local/metacharacter hosts, leading-hyphen
            // or shell-metacharacter usernames, tag rules, and length bounds)
            // as interactive profile creation. Private/loopback hosts remain
            // allowed on import.
            let validatedName: String
            let validatedHost: String
            let validatedPort: Int
            let validatedUsername: String
            let validatedDomain: String
            let validatedNotes: String
            let validatedTags: [String]
            do {
                validatedName = try ProfileValidator.validateName(name)
                validatedHost = try ProfileValidator.validateHost(host, blockPrivateRanges: false, blockLocalhost: false)
                validatedPort = try ProfileValidator.validatePort(port)
                validatedUsername = try ProfileValidator.validateUsername(username)
                validatedDomain = try ProfileValidator.validateDomain(domain)
                validatedNotes = try ProfileValidator.validateNotes(notes)
                validatedTags = try ProfileValidator.validateTags(tags)
            } catch let error as ProfileValidator.ValidationError {
                throw ImportError.invalidProfileData(index: index, reason: error.localizedDescription)
            }

            return ConnectionProfile(
                id: profileId,
                name: validatedName,
                protocolType: proto,
                host: validatedHost,
                port: validatedPort,
                username: validatedUsername,
                domain: validatedDomain,
                notes: validatedNotes,
                tags: validatedTags,
                isFavorite: isFavorite,
                connectOnOpen: connectOnOpen,
                sshKeyPath: sshKeyPath ?? ""
            )
        }
    }

    struct ExportData: Codable {
        let version: Int
        let exportDate: Date
        let profiles: [ProfileDTO]
    }

    // MARK: - Export

    static func exportProfiles(_ profiles: [ConnectionProfile]) -> Data? {
        let dtos = profiles.map { ProfileDTO(from: $0) }
        let export = ExportData(
            version: 1,
            exportDate: Date(),
            profiles: dtos
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        do {
            let data = try encoder.encode(export)
            AppLogger.shared.log("Exported \(profiles.count) profiles")
            return data
        } catch {
            AppLogger.shared.log("Export failed: \(error)", level: .error)
            return nil
        }
    }

    static func exportToFile(_ profiles: [ConnectionProfile], url: URL) -> Bool {
        guard let data = exportProfiles(profiles) else { return false }
        do {
            try data.write(to: url)
            return true
        } catch {
            AppLogger.shared.log("Export to file failed: \(error)", level: .error)
            return false
        }
    }

    // MARK: - Import (Secure)

    /// Securely import profiles from data with validation
    static func importProfiles(from data: Data) throws -> [ConnectionProfile] {
        // Check file size
        guard data.count <= maxImportFileSize else {
            throw ImportError.fileTooLarge(size: data.count)
        }
        
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let export: ExportData
        do {
            export = try decoder.decode(ExportData.self, from: data)
        } catch {
            throw ImportError.invalidJSON(error.localizedDescription)
        }
        
        // Check version
        guard export.version == 1 else {
            throw ImportError.invalidVersion(export.version)
        }
        
        // Check profile count
        guard export.profiles.count <= maxProfilesPerImport else {
            throw ImportError.tooManyProfiles(count: export.profiles.count)
        }
        
        // Validate and convert each profile
        var profiles: [ConnectionProfile] = []
        for (index, dto) in export.profiles.enumerated() {
            let profile = try dto.toProfile(at: index)
            profiles.append(profile)
        }
        
        AppLogger.shared.log("Imported \(profiles.count) profiles (version \(export.version))")
        return profiles
    }

    /// Securely import profiles from file with validation
    static func importFromFile(_ url: URL) throws -> [ConnectionProfile] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ImportError.invalidJSON("Cannot read file: \(error.localizedDescription)")
        }
        
        return try importProfiles(from: data)
    }
}
