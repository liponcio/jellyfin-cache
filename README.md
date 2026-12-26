# Jellyfin Cache with Preloader

Native Bash script that automatically preloads videos (and external subtitles indexed by Jellyfin) from the Unraid array to a fast cache pool (cache from now on), based on real user activity.
Makes sense if you have an array composed entirely of mechanical HDD or if your Jellyfin library is in a mechanical HDD.

You can define priorities by library, ignore certain users or even define a number of inactivity days for the users to be ignored.
Tries to copy the files to the cache (movies or series). In case of series it preloads the next PREFETCH_EPISODES episodes. After a file is marked as seen in Jellyfin the script deletes the file (under certain conditions, see file deletion rules and examples) 

It runs directly on the host (tested in Unraid **7.2.9** on **User Scripts** plugin).

---

## Requirements

- **Bash 4+** (required for associative arrays declare -A)
- System commands: curl, jq, flock, df, stat, date, find, sort, cp, mv, rm, mkdir, awk, ionice

The script automatically verifies at startup that all required commands exist and exits with a clear error if any are missing.

---

## What it has/does

- **No weird third party dependencies:** Starts directly on Unraid.
- **Minimized HDD access (preserves *spindown*):**
  - **Subtitles via API:** Never scans folders on the array to look for .srt/.ass files.
  - **SSD-first check:** Before accessing the array, the script checks whether the file already exists in the cache. If it is already cached, it never touches the HDDs.
- **Gentle I/O:** Copies run in *Idle* class, immediately yielding priority if someone is reading from an HDD at the same time.
- **Atomic writes:** Always copies to file.tmp and renames only upon completion. Prevents corrupted or truncated files if interrupted.
- **Safe with spaces, accents, and special characters:** Best effort on avoiding errors while checking the library with spaces, special characters, etc...
- **Robust and predictable:**
  - prevents two simultaneous runs.
  - several guards implemented against common errors.
  - tried to reduce the scans and sorts deletion candidates to the minimum.
  - tried to avoid repeated API calls.
  - Batched field extraction to reduce the number of external processes.
- **Toggleable logging:** I'm an info maniac so if you want to see what's happening **SILENT=false** prints all steps, item counts per source/library, and total runtime; **SILENT=true** suppresses the output.

---

## How It Works

1. **Concurrency lock**: To prevent overlapping runs.
2. **User filtering:**
  - Reads users from the Jellyfin API.
  - Ignores any user listed in IGNORED_USERS (*case-insensitive*).
  - Ignores users with no activity in the last MAX_INACTIVE_DAYS days.
3. **Active sessions (gets priority 0):** Reads active sessions (excluding ignored users) and protects everything currently playing, including external subtitles.
4. **Content collection per active user:**
  - **Resume** and **NextUp** → Priority **1** (+ the next PREFETCH_EPISODES episodes for series).
  - **Favorites** (Movie and Episode) → Priority **1**.
  - **Latest** per library configured in LIBRARY_CONFIG → Uses the limit and priority defined for each library, ignoring items older than LATEST_MAX_AGE_DAYS days. For series, it also includes the next PREFETCH_EPISODES episodes.
  - Once a library is collected (e.g., across shared Views), it is not fetched twice.
5. **Cache cleanup (cache only):** Removes .tmp files, files that are no longer active or playing, and empty folders.
6. **Ordered copy:** Sorts all missing files by:
  1. **Priority** ascending (0 → 1 → 2 → 3)
  2. **Creation date** descending (newest first)
  3. **Relative path** (alphabetical tie-breaker)
7. **Final cleanup:** Removes any remaining empty folders and logs the total runtime.

---

## Priority Levels

| Priority | Source |
| :--- | :--- |
| **0** | Currently playing media (active session) — **never deleted** |
| **1** | *Resume*, *Next Up* (+ prefetch), *Favorites*, and recent items from priority 1 libraries |
| **2** | Recent items from priority 2 libraries |
| **3** | Recent items from priority 3 libraries |

Priority 2 and 3 are optional. If you only use Priority 1, the script copies missing files starting with the most recently created ones, and it will never delete a Priority 1 file to make room for another Priority 1 file.

---

## File Deletion Rules

A file inside the cache is deleted in two situations:

1. **Normal cleanup:**
  - It is a temporary *.tmp file (leftover from an interrupted copy); **or**
  - It is not in the active file list **and** is not in an active playback session.
2. **Space freeing:**
  - Before copying a new file, the script checks whether the free space is bigger than the configured value (MIN_FREE_GB).
  - If space needs to be freed, it considers **only** files that:
    - Are **not** .tmp and are **not** an active session
    - Have a **lower priority** (a **higher** number) than the file being copied.
  - Deletion order: **lowest priority first** (3 before 2 and 2 before 1), and within the same priority, **largest file first**.
  - If there is still not enough space to keep MIN_FREE_GB, the new file is skipped.

---

## File Copy Rules

- A file is only copied if it **does not already exist**.
- Files are never duplicated: if multiple sources or users point to the same file, it appears only once.
- If a file is already in cache or prepared to be copied to cache and shows up again:
  - It keeps the **best priority** (lowest number).
  - It keeps the **newest date** by creation date on Jellyfin.
  - It keeps the **largest size** reported by the API.

---

## Disclaimer

This script has been tested and runs smoothly on my own Unraid setup for several months, but use it at your own risk. 
I am not responsible for any data loss, accidental deletions, or system issues caused by misconfiguration (such as setting the wrong CACHE_ROOT path) or unexpected behavior. 
Double-check your paths and keep backups before running it.

---

## Configuration & Required Syntax

| Variable | Example | Description |
| :--- | :--- | :--- |
| SILENT | false | true suppresses logs; false prints all steps with timestamps |
| CACHE_POOL_MOUNT | "/mnt/appdata_pool" | Mount point of the destination cache pool |
| CACHE_ROOT | "${CACHE_POOL_MOUNT}/jellyfin_cache" | Folder where cached files are stored, AKA the cache |
| ARRAY_ROOT | "/mnt/user0" | Media source on the array (bypassing cache) |
| JELLYFIN_URL | "http://192.168.8.10:8096" | Jellyfin server URL |
| JELLYFIN_API | "YOUR_JELLYFIN_API_KEY" | Jellyfin API token (**do not share your API KEY**) |
| MIN_FREE_GB | 50 | Minimum free space to preserve on the pool |
| PREFETCH_EPISODES | 2 | Upcoming episodes to preload for series |
| DEFAULT_LIBRARY_LIMIT | 3 | Maximum recent items (Latest) per library |
| MAX_INACTIVE_DAYS | 20 | Days of inactivity before ignoring a user |
| LATEST_MAX_AGE_DAYS | 10 | Maximum age (days) for recent items |
| IGNORED_USERS | See the Bash Array Caveats | Users to be ignored, particularly interesting if you have a different user just to manage your Jellyfin |
| PATH_MAPPINGS | See the Bash Array Caveats | path mappings between your Jellyfin and your array |
| LIBRARY_CONFIG | See the Bash Array Caveats | libraries to check in your Jellyfin |

### Bash Array Caveats

- **IGNORED_USERS (space-separated, NOT comma-separated):**
  - No ignored users: IGNORED_USERS=()
  - With ignored users: IGNORED_USERS=("user1" "user2")
  - *(Wrong: IGNORED_USERS=("user1","user2") — Bash treats that as a single user named user1,user2.)*
  - *(Avoid IGNORED_USERS=(""), although the script safely ignores empty entries.)*

- **PATH_MAPPINGS (format "container_path|host_relative_path"):**
  - Must match your Jellyfin Docker volume mappings vs. the real path under ARRAY_ROOT.
  - Example: You define in your Jellyfin a path for movies as */data/movies* and that path is mapped as *ARRAY_ROOT/data/media/movies* in your array directories, so your path mapping is "/data/movies|data/media/movies"; it maps /data/movies/Movie.mkv to /mnt/user0/data/media/movies/Movie.mkv.

- **LIBRARY_CONFIG (one library per line, NO commas at the end):**
  - Disable recent items from all libraries:
    declare -A LIBRARY_CONFIG=()
  - With one or more libraries (format: ["Exact Jellyfin Name"]="limit|priority"):
    declare -A LIBRARY_CONFIG=(
      ["Movies"]="3|1"
      ["TV Shows"]="3|1"
      ["Anime"]="2|2"
    )
  - Using the default limit variable (DEFAULT_LIBRARY_LIMIT):
    ["Documentaries"]="${DEFAULT_LIBRARY_LIMIT}|3"
  - The variable **NEEDS** to start with **declare -A**, otherwise it won't work.
  - *(Case-sensitive and accent-sensitive: "movies" or "Deja vu" will NOT match "Movies" or "Déjà vu".)*
  - *(Wrong: adding commas between lines or forgetting the quotes around the name or values.)*
  - *(The number before | is the maximum recent items to fetch for that library; the number after | is the priority, from 1 to 3.)*

---

## Final Notes

- **External subtitles:** Because they are discovered through the Jellyfin API, only subtitles already indexed by Jellyfin are included.
- **Scheduling:** Recommended to run via the Unraid **User Scripts** plugin (e.g., hourly or a few times a day).

---

## FAQ

### Why?
I read about scripts for Plex that did this but never used them for several reasons. Either they didn't do what I wanted, or they were only for Plex and not Jellyfin. So in the end created my own.
I've been using and improving this for a couple of months, and I feel it is pretty robust, so why not share with the world?

### How does prefetching work across seasons?
Assuming PREFETCH_EPISODES=3: if a user is watching the second-to-last episode of a season (and another season exists), the script prefetches the final episode of the current season plus Ep. 1 and Ep. 2 of the next season.

### What if multiple users are watching different episodes of the same series?
Each user keeps their own episode plus the next PREFETCH_EPISODES episodes, with no duplicates. An episode is only removed once no active user needs it. For example, with PREFETCH_EPISODES=2 and User A on Ep. 2:

- **User B on Ep. 3 (overlap):** Ep. 2–5 are cached (Ep. 1 is removed as both have marked it as seen, Ep. 3 and Ep. 4 are not duplicated).
- **User B on Ep. 5 (adjacent):** Ep. 2–7 are cached.
- **User B on Ep. 7 (gap):** Ep. 2–4 and Ep. 7–9 are cached (Ep. 5 and Ep. 6 are removed).

If either user is actively playing an episode, it is also elevated to **Prio 0**.

### What if the same movie appears in Latest movies (priority 2) and in Favorites (priority 1)?
- The script stores the movie only once with **Prio 1** (best priority wins).

### What happens if the cache pool is low on space (below MIN_FREE_GB)?
The script never deletes active files just to free space back above MIN_FREE_GB. It only attempts to free space when copying a new item, deleting **lower-priority** files first (largest first within the same priority):

- **Example:** MIN_FREE_GB=50, free space = 48 GB, new **Prio 1** movie = 6 GB → deletes the largest **Prio 3** files, then **Prio 2** if needed.
- It **never** deletes **Prio 0** (active sessions) or other **Prio 1** files to make room for a Prio 1 file.
- If no lower-priority files are available to remove, the new item is skipped until space frees up naturally during normal cleanup.

### What happens if I rename or remove a library in Jellyfin?
Since LIBRARY_CONFIG is case-sensitive and must match the exact library names in Jellyfin, renamed libraries will be skipped until you update the configuration.
Any files that belonged only to the removed library will be deleted from the cache during the next cleanup run (unless they are currently playing or matched by another rule like Favorites or Resume).

### Can this script modify or delete files from my array?
No. The array is strictly read-only for this script. It only deletes files inside your cache.

### What if I do not want external subtitles to be copied?
The script automatically includes external subtitles indexed by Jellyfin so they stay in cache alongside the video. They are usually only a few kilobytes, so they have virtually no impact on space or copy time.

### What happens if the server restarts or the script is killed mid-copy?
Files are copied as temporary .tmp files and only renamed once the transfer finishes. On the next run, any leftover .tmp files are automatically removed, so you will never end up with corrupted or half-copied media in the cache.

### What happens if Unmanic, Tdarr, Sonarr, or Radarr renames or replaces a file?
It depends on whether the filename changed and whether Jellyfin has rescanned the library:

- Filename or extension changed (after Jellyfin scans): The old file is no longer listed by the Jellyfin API, so it is deleted from the cache during cleanup and the new file is copied on the same run.
- Filename changed (before Jellyfin scans): The old cached file stays until Jellyfin updates its library.
- File replaced with the exact same name: To avoid waking the HDDs, the script only checks if the file already exists in the cache, not its size or timestamp. The old version stays in the cache until it becomes inactive and is cleaned up, or until you delete it manually from the cache folder.

### What happens if I manually delete a file from the cache folder?
Nothing breaks. If that file is still active in Jellyfin, the script simply copies it again from the array on the next run.

### What happens if a scheduled run starts while the previous one is still copying?
The script uses a lock file to prevent overlapping executions. If a large copy is still running when the next scheduled run triggers, the new run exits immediately and silently without interfering with the current one.

### How do ignored and inactive users behave?
- **Ignored users** (`IGNORED_USERS`): excluded from every step, including active sessions. Nothing they play is copied or protected as **Prio 0**.
- **Inactive users** (`MAX_INACTIVE_DAYS`): their items are no longer kept in the cache (unless needed by another active user or library rule). As soon as they log in or watch something again, their items return on the next run.

### Why wasn't a newly added movie or episode cached even though I see it in Latest on Jellyfin?
The script filters Latest items using LATEST_MAX_AGE_DAYS based on a date reported by Jellyfin. If an item's creation date is older than that limit (or if the library has already reached its configured item limit with newer items), it is skipped.

### If I set SILENT=true, will errors still be shown?
Yes. SILENT=true only suppresses normal informational log messages. Missing dependency errors and HTTP/API errors from curl are still printed to standard error.

### What happens if a file exists in Jellyfin but is missing or unreadable on the array?
The script skips it during the copy phase without failing the whole run.

### What happens if I leave LIBRARY_CONFIG empty?
No specific library is scanned for recent (Latest) items. However, for active and non-ignored users, the script still automatically collects activity-based content across all libraries:

- **Active sessions** (Priority **0**) — whatever is currently playing.
- **Resume** and **Next Up** (Priority **1**) — in-progress movies/episodes and upcoming episodes (+ PREFETCH_EPISODES for series).
- **Favorites** (Priority **1**) — movies and episodes marked as favorites.

### I'm pretty sure you used AI for this!
Guilty as charged. Over the past few months of manually refining this, I used AI to check that the script was ready to share and easy to configure, and to help put this README together.
Luckily, that didn't erase 25+ years of professional programming across multiple languages. Feel free to fork it and rewrite it from scratch if you prefer.

---

### License : MIT
