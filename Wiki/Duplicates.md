# Duplicates

Duplicates finds identical copies of a photo or video in your library and merges them. Identical means the same bytes and the same details. The details are capture time, place, camera, pixel size, duration, and file type. The file name does not count.

## Open Duplicates

- **iPhone and iPad:** Open **Collections**, then **Duplicates** in the **Utilities** section.
- **Mac:** Select **Duplicates** in the **Utilities** section of the sidebar.

The switch at the top changes between the lists. On the Mac, it is in the toolbar. A list appears in the switch when it has groups:

- **Identical:** identical copies, which you can merge.
- **Details:** the same photo with different details.
- **Possible:** different files that are possibly the same photo.
- **Moments:** different photos that were taken within a few seconds.

The badge shows how many copies **Merge All** would move to Recently Deleted. The badge appears after the check of this launch has finished and every group passed the check. Before that, there is no badge.

## The check

Duplicates checks every candidate group before it shows a result. While the check runs, the screen shows **Checking duplicates** and a progress indicator. After the first step, the indicator shows a percentage. The screen shows no group yet. **Merge All** is dimmed. When the check ends, the screen shows only the final groups.

The app does not store the result of the check. After each launch, the first time that you open Duplicates, the app checks again. On a large library, this can take a while.

If the app still builds its index of your library, the screen shows **Still checking your library. More duplicates can appear.** above the groups. If no group exists yet, the screen shows **Checking Your Library**.

If the app cannot read some photos, the screen says how many photos could not be checked. If the check does not finish, the screen says **The library check did not finish.** and offers **Try again**. If the app cannot read the library, the screen says **The duplicates could not be loaded.** and offers **Try again**.

## Read a group

Each group shows the identical copies of one photo. The group header shows the capture date. Each copy shows its file size. Below the group, the app shows the space that the group frees once Recently Deleted is emptied, for example **Merge frees 2.1 MB**.

One copy of each group stays. The group tells you which one and why, for example **Stays: favorite** or **Stays: in one of your albums**. The copy that stays keeps its favorites and albums.

The app picks the copy that stays from facts on the Proton server only: shared, in one of your albums, favorite, then the oldest capture date. If another copy has attached files or stored details that this one lacks, such as the video of a Live Photo, that copy can stay instead. What this device backed up does not count. Every device therefore keeps the same copy.

Select **Merge** below a group to merge that group.

To keep another copy, select the circle on that copy, then select **Merge**. The other copies move to Recently Deleted. A copy with a detail that the chosen one lacks, also on an attached file, stays in the library.

If the marked copy lacks a detail of another copy, **Keep This Copy** also appears below the group. It gives up this detail. The app asks you before it moves anything. A copy with another picture orientation stays in the library.

Tap or click a copy to open it in the viewer. The viewer shows the other copies of the group in a filmstrip. Use **Keep This Copy** to choose the copy that stays, and **Merge** to merge the group.

## Merge All

**Merge All** merges every group. It is dimmed while the check runs.

Select **Merge All**. An alert asks you to confirm. If every group was checked, the title shows the number of copies. If a group could not be checked, the title says **Merge Duplicates?** and shows no number. Select **Merge** to continue or **Cancel** to stop. After you select **Merge**, Merge All checks that group first and shows **Checking duplicates** with **Stop**.

The app merges one group after the other. A bar at the bottom of the list shows **Merging Duplicates** and the running group, for example **Group 3 of 40**. While a file is copied, the bar also shows its size, for example **20 MB of 50 MB**. The bar stays in place when you scroll.

Select **Stop** to stop after the group that is already in work. Until then, the bar shows **Stopping…**. The groups that were not merged stay in the list. Start Merge All again to merge them.

When the merge ends, the bar shows the number of merged copies, for example **12 copies merged**, and what could not be merged. If a merge failed for a temporary reason, the bar offers **Try Again**. Close the bar when you have read it.

If the connection is interrupted for a short time, for example when you change from Wi-Fi to Ethernet, the merge waits and continues. After about 20 seconds without a connection it stops and shows **Connection interrupted.** The other groups stay as they are.

On iPhone and iPad, Merge All continues when you leave the app or the screen locks. The system shows its progress, and you can stop it there. If the device is hot or short of memory, the merge waits until the device recovers or you return to the app. If the system does not allow the background work, for example because Background App Refresh is off, or if you merge a single group, the merge pauses in the background and continues when you return.

If the system ends the background work while the app is not open, Merge All stops. Start it again to merge the other groups. It does not continue after the app is quit.

## Same photo, different details

This list holds copies of the same photo whose date, place, or other details differ. Below each copy, the app shows the details that the copies do not share, and **missing** when a copy lacks one. The top of the list shows the number of groups and how many have a suggestion, for example **12 with a suggestion · 3 to compare**. Select the info button to read what the list contains.

The app marks the best copy of each group: the copy with every detail of the others, also on attached files, or else the copy with the most details. If copies have different dates and nothing else decides, it marks the earliest one. Tags, favorites, and albums of the other copies move to the copy that stays.

**Merge All** merges every group whose marked copy has every detail. In the other groups, some details would go with the other copies, so you confirm each of them with **Keep This Copy**. **Merge All** is dimmed if there is no group for it.

If another copy has an attached file that the suggested copy lacks, for example the original of an edited photo, the app copies the file to the suggested copy first. This follows your mobile data setting. If the file cannot be copied, every copy of the group stays.

Proton does not add a file to a photo that is already in an album. The app then marks a copy that has the file, even if another copy has more details.

The app picks the copy in this list, so every device keeps the same one. The other copies move to Recently Deleted. Favorites, albums, and attached files still reach the copy that stays.

If the app cannot mark a copy, the group says why. Select **Compare Copies** below the group to look at them. The first copy opens in the viewer, and you can move the copies that you do not need to the Trash.

## Possibly the same photo

This list holds different files that show the same picture in another size or quality, for example a smaller copy or another format. The app compares the capture time, the camera, the shape, and the picture itself. It uses the thumbnail on this device and downloads nothing.

A photo appears here after its thumbnail is on this device. A second shot from a camera that hardly moved can still appear. The app never merges or deletes these files. Compare them, and move the ones that you do not need to the Trash.

## Taken seconds apart

This list holds different photos that were taken with the same camera within 10 seconds and 200 meters. Photos without a place are not listed. The app never merges them. Compare the photos and move the ones that you do not need to the Trash.

On a large library, the app reads the newest photos first and continues each time that you open Duplicates. It pauses when the device is hot or short of memory. The list holds about 10,000 photos. Older ones follow when listed photos leave your library.

## What happens to the merged copies

Merging moves the other copies of each group to [[Recently Deleted|Recently-Deleted]]. You can restore them from there.

Merging alone does not free storage in Proton Drive. Storage is freed only when Recently Deleted is emptied. The screen shows this, for example **Merging all frees 3.4 GB once Recently Deleted is emptied.**

## Copies that stay

Some copies stay in the library after a merge. The app then tells you how many copies it did not move, and why. The reason also shows below the group, after **Not Merged:**. For example:

- It is shared with others.
- The backup of this device still needs it.
- An edit is still being backed up.
- It has an extra file that would be lost. An extra file is, for example, a Live Photo video or the original of an edited photo.
- Its date, place, or other details differ.
- It could not be read. Try again later.

If the copy that you chose to keep cannot be read, the group is not merged. The app shows **Not Merged**: **The photo to keep could not be read. Choose another one or try again later.**

## If a merge fails

If some groups do not merge, the app shows **Merge Failed** and asks you to check your connection and try again.

If no group of a batch can be merged, for example without a connection, Merge All stops and shows **Merging stopped. X of Y groups were merged.**
