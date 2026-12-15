import Foundation
import SwiftData

// MARK: - Wire rows (PostgREST schemas)
extension CloudSyncService {
    // MARK: - Media items

    struct RemoteMediaItem: Codable, SyncRow {
        var user_id: String
        var media_id: String
        var type: String
        var state: String
        var taste: String
        var custom_poster_url: String?
        var is_soft_deleted: Bool
        var last_interaction_date: String?
        var last_state_change_date: String?
        /// When the title joined the library. Unlike last_interaction_date it never moves, so
        /// the other device can order "Recently Added" by it (and adopt it for old rows).
        var date_added: String?
        /// The extracted poster palette. Derived, so it takes no part in any conflict — it rides
        /// along with the row.
        var theme_color_hex: String?
        var theme_muted_color_hex: String?
        var theme_secondary_color_hex: String?
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, media_id, type, state, taste, custom_poster_url, is_soft_deleted, last_interaction_date, last_state_change_date, date_added, theme_color_hex, theme_muted_color_hex, theme_secondary_color_hex, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(type, forKey: .type)
            try container.encode(state, forKey: .state)
            try container.encode(taste, forKey: .taste)
            // The poster is a rider, like the palette: a device holding none has nothing to say
            // about it, so the key is omitted rather than sent as `null`. An explicit null clears
            // the column — which is how one device erased a poster another had set, whenever it
            // pushed an edit without having received the poster first.
            //
            // A deliberate "reset to default" still has to travel, so it is sent as an empty
            // string: absent means "no opinion", `""` means "cleared", a URL means "this one".
            // `effectiveCustomPosterURL` folds absent and empty back into "no poster" for the UI.
            if let custom_poster_url {
                try container.encode(custom_poster_url, forKey: .custom_poster_url)
            }
            try container.encode(is_soft_deleted, forKey: .is_soft_deleted)
            try container.encode(last_interaction_date, forKey: .last_interaction_date)
            try container.encode(last_state_change_date, forKey: .last_state_change_date)
            try container.encode(date_added, forKey: .date_added)
            // All or nothing, and nothing rather than an explicit null.
            //
            // `encodeIfPresent` per field made rows disagree about their key set: a batch with one
            // title whose palette had been extracted and one whose had not sent two different object
            // shapes, and PostgREST rejects that with PGRST102 ("All object keys must match") — the
            // whole push failed with a 400, not just the unnamed rows. So a row carries all three
            // keys or none, and `pushMediaItems` posts the two shapes as separate batches.
            //
            // An explicit null still means "clear it", which is why rows without a palette send no
            // key at all: this device has nothing to say about the colour, not a value of empty.
            if theme_color_hex != nil || theme_muted_color_hex != nil || theme_secondary_color_hex != nil {
                try container.encode(theme_color_hex, forKey: .theme_color_hex)
                try container.encode(theme_muted_color_hex, forKey: .theme_muted_color_hex)
                try container.encode(theme_secondary_color_hex, forKey: .theme_secondary_color_hex)
            }
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    // MARK: - TV episodes

    struct RemoteEpisode: Codable, SyncRow {
        var user_id: String
        var episode_id: String
        var show_id: String
        var season_number: Int
        var episode_number: Int
        var is_watched: Bool
        var watched_date: String?
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, episode_id, show_id, season_number, episode_number, is_watched, watched_date, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(episode_id, forKey: .episode_id)
            try container.encode(show_id, forKey: .show_id)
            try container.encode(season_number, forKey: .season_number)
            try container.encode(episode_number, forKey: .episode_number)
            try container.encode(is_watched, forKey: .is_watched)
            try container.encode(watched_date, forKey: .watched_date)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    // MARK: - Collections

    struct RemoteCollection: Codable, SyncRow {
        var user_id: String
        var collection_id: String
        var name: String
        var system_image: String
        var notes: String?
        var is_pinned: Bool
        var is_smart: Bool
        var smart_rules: String?
        var completed_item_ids: [String]
        var is_deleted: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, collection_id, name, system_image, notes, is_pinned, is_smart, smart_rules, completed_item_ids, is_deleted, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Every key is encoded explicitly, including nulls. The synthesized encoder uses
            // encodeIfPresent for optionals, so a batch mixing rows with and without `notes`
            // sent inconsistent objects and PostgREST rejected it with PGRST102
            // ("All object keys must match"). RemoteMediaItem/RemoteEpisode do the same.
            try container.encode(user_id, forKey: .user_id)
            try container.encode(collection_id, forKey: .collection_id)
            try container.encode(name, forKey: .name)
            try container.encode(system_image, forKey: .system_image)
            try container.encode(notes, forKey: .notes)
            try container.encode(is_pinned, forKey: .is_pinned)
            try container.encode(is_smart, forKey: .is_smart)
            try container.encode(smart_rules, forKey: .smart_rules)
            try container.encode(completed_item_ids, forKey: .completed_item_ids)
            try container.encode(is_deleted, forKey: .is_deleted)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    struct RemoteCollectionItem: Codable, SyncRow {
        var user_id: String
        var collection_id: String
        var media_id: String
        var is_deleted: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, collection_id, media_id, is_deleted, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(collection_id, forKey: .collection_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(is_deleted, forKey: .is_deleted)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    // MARK: - Watch history

    struct RemoteWatchCycle: Codable, SyncRow {
        var user_id: String
        var cycle_id: String
        var media_id: String
        var kind: String
        var started_at: String
        var completed_at: String?
        var state: String
        var is_rewatch: Bool
        var is_complete: Bool
        var scope_episode_ids: [String]
        var is_backfilled: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, cycle_id, media_id, kind, started_at, completed_at, state
            case is_rewatch, is_complete, scope_episode_ids, is_backfilled, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Every key explicit, including nulls: the synthesized encoder omits nil
            // optionals, and PostgREST rejects a batch with differing keys (PGRST102).
            try container.encode(user_id, forKey: .user_id)
            try container.encode(cycle_id, forKey: .cycle_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(kind, forKey: .kind)
            try container.encode(started_at, forKey: .started_at)
            try container.encode(completed_at, forKey: .completed_at)
            try container.encode(state, forKey: .state)
            try container.encode(is_rewatch, forKey: .is_rewatch)
            try container.encode(is_complete, forKey: .is_complete)
            try container.encode(scope_episode_ids, forKey: .scope_episode_ids)
            try container.encode(is_backfilled, forKey: .is_backfilled)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    struct RemoteWatchEvent: Codable, SyncRow {
        var user_id: String
        var event_id: String
        var cycle_id: String
        var media_id: String
        var episode_id: String?
        var watched_at: String
        var source: String
        var timezone_identifier: String?
        var runtime_minutes: Int?
        var voided_at: String?
        var deduplication_key: String
        var is_backfilled: Bool
        var updated_at: String?

        enum CodingKeys: String, CodingKey {
            case user_id, event_id, cycle_id, media_id, episode_id, watched_at, source
            case timezone_identifier, runtime_minutes, voided_at, deduplication_key
            case is_backfilled, updated_at
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(user_id, forKey: .user_id)
            try container.encode(event_id, forKey: .event_id)
            try container.encode(cycle_id, forKey: .cycle_id)
            try container.encode(media_id, forKey: .media_id)
            try container.encode(episode_id, forKey: .episode_id)
            try container.encode(watched_at, forKey: .watched_at)
            try container.encode(source, forKey: .source)
            try container.encode(timezone_identifier, forKey: .timezone_identifier)
            try container.encode(runtime_minutes, forKey: .runtime_minutes)
            try container.encode(voided_at, forKey: .voided_at)
            try container.encode(deduplication_key, forKey: .deduplication_key)
            try container.encode(is_backfilled, forKey: .is_backfilled)
            try container.encode(updated_at, forKey: .updated_at)
        }
    }

    /// `media_id` → `date_added` for every cloud row, so a sync can tell which local titles
    /// still need their added date backfilled.
    struct RemoteMediaDateAdded: Codable, SyncRow {
        var user_id: String
        var media_id: String
        var date_added: String?
    }
}
