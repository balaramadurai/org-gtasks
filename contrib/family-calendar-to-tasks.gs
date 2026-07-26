// =============================================================
// Family Calendar ↔ Google Tasks Bidirectional Bridge
// =============================================================
// Google Apps Script that provides bidirectional sync between a
// shared family Google Calendar and Google Tasks. Tasks then
// sync to Emacs org-mode via org-gtasks.
//
// Flows:
//   Calendar → Tasks: Events with TODO: prefix become tasks
//   Tasks → Calendar: New tasks in Family list become calendar events
//   Completion:       DONE in org → task completed → calendar updated
//
// Setup:
// 1. Go to https://script.google.com and create a new project
// 2. Paste this entire file as Code.gs
// 3. Enable the "Google Tasks API" under Services (+ button)
// 4. Update CONFIG below with your calendar ID
// 5. Run setupTrigger() once to start the 15-minute polling
// 6. Authorize when prompted
// =============================================================

// =============================================================
// Configuration
// =============================================================
const CONFIG = {
  // Your shared family calendar ID
  // Find it: Google Calendar → Settings → Calendar ID
  // Looks like: abc123@group.calendar.google.com
  FAMILY_CALENDAR_ID: "n27h291eqs8llmj8n0fqrjqic4@group.calendar.google.com",

  // Google Task list name for family tasks
  // The script will create this list if it doesn't exist
  TASK_LIST_NAME: "Family",

  // How far back to look on first run (in days)
  INITIAL_LOOKBACK_DAYS: 7,

  // Filtering mode: "all", "color", "keyword", "allday"
  //   "all"     - every event becomes a task
  //   "color"   - only events with specific colors
  //   "keyword" - only events whose title matches a keyword prefix
  //   "allday"  - only all-day events become tasks (timed events are ignored)
  FILTER_MODE: "keyword",

  // Colors that indicate a task (when FILTER_MODE = "color")
  // Google Calendar color IDs:
  //   1=Lavender, 2=Sage, 3=Grape, 4=Flamingo, 5=Banana,
  //   6=Tangerine, 7=Peacock, 8=Graphite, 9=Blueberry,
  //   10=Basil, 11=Tomato
  TASK_COLORS: ["11", "6"],  // Tomato and Tangerine by default

  // Keyword prefixes that indicate a task (when FILTER_MODE = "keyword")
  // Case-insensitive matching
  TASK_KEYWORDS: ["T:", "TODO:", "TASK:"],

  // Mark completed tasks on the calendar?
  // Adds a checkmark prefix to the event title
  MARK_COMPLETED_ON_CALENDAR: true,

  // Color to set on calendar event when task is completed
  // Set to null to leave color unchanged
  COMPLETED_COLOR: "2",  // Sage (greenish)

  // --- Reverse bridge: Tasks → Calendar ---

  // Create calendar events from new tasks in the Family list?
  TASKS_TO_CALENDAR: true,

  // Color for calendar events created from tasks
  // Tomato (red) so family can see these are tasks
  TASK_EVENT_COLOR: "11",

  // Default event duration in minutes (for tasks without a time)
  TASK_EVENT_DURATION_MINUTES: 30,

  // Add email reminders to calendar events created from tasks?
  // This is what family wants — email notifications
  TASK_EVENT_REMINDER_MINUTES: [60 * 24, 60],  // 1 day before, 1 hour before
};

// =============================================================
// Main: Process new calendar events
// =============================================================
function processCalendarEvents() {
  const props = PropertiesService.getScriptProperties();
  const taskListId = getOrCreateTaskList_(CONFIG.TASK_LIST_NAME);

  // Determine the time window to scan
  const lastRun = props.getProperty("lastRunTime");
  const startTime = lastRun
    ? new Date(lastRun)
    : new Date(Date.now() - CONFIG.INITIAL_LOOKBACK_DAYS * 24 * 60 * 60 * 1000);
  const now = new Date();

  // Fetch events from family calendar in the time window
  // Look ahead 90 days for future events created since last run
  const endTime = new Date(now.getTime() + 90 * 24 * 60 * 60 * 1000);
  const calendar = CalendarApp.getCalendarById(CONFIG.FAMILY_CALENDAR_ID);

  if (!calendar) {
    Logger.log("ERROR: Calendar not found: " + CONFIG.FAMILY_CALENDAR_ID);
    return;
  }

  // Scan from now (not lastRun) so we always find the next upcoming occurrence
  // For non-recurring events, lastRun filtering happens via processedIds
  const events = calendar.getEvents(now, endTime);
  const processedIds = JSON.parse(props.getProperty("processedEventIds") || "{}");
  const recurringSeriesActive = JSON.parse(props.getProperty("recurringSeriesActive") || "{}");
  let newTaskCount = 0;

  // Pre-fetch existing task titles once (single API call)
  // Only check active (non-completed) tasks for duplicates — completed tasks
  // should not block new recurring instances from being created
  const existingTitles = getExistingTaskTitles_(taskListId, false);

  // For recurring events: group occurrences by series, keep only the earliest
  // For non-recurring events: process directly
  const nextOccurrenceBySeriesId = {};

  for (const event of events) {
    const title = event.getTitle();

    // Quick keyword filter first
    if (CONFIG.FILTER_MODE === "keyword") {
      const titleLower = title.toLowerCase();
      if (!CONFIG.TASK_KEYWORDS.some((kw) => titleLower.startsWith(kw.toLowerCase()))) continue;
    }

    // Skip cancelled / completed
    if (event.getMyStatus() === CalendarApp.GuestStatus.NO) continue;
    if (isMarkedComplete_(title)) continue;

    // Apply full filter for non-keyword modes
    if (CONFIG.FILTER_MODE !== "keyword" && !shouldCreateTask_(event)) continue;

    const eventId = event.getId();

    if (event.isRecurringEvent()) {
      // Group recurring events by series — keep only the earliest future occurrence
      const seriesId = getSeriesId_(eventId);

      // Skip if we already have an active (uncompleted) task for this series
      if (recurringSeriesActive[seriesId] && !recurringSeriesActive[seriesId].completed) continue;

      const eventStart = event.isAllDayEvent()
        ? event.getAllDayStartDate()
        : event.getStartTime();

      if (!nextOccurrenceBySeriesId[seriesId] ||
          eventStart < nextOccurrenceBySeriesId[seriesId].start) {
        nextOccurrenceBySeriesId[seriesId] = {
          event: event,
          eventId: eventId,
          start: eventStart,
        };
      }
    } else {
      // Non-recurring: skip if already processed
      if (processedIds[eventId]) continue;

      // Check for duplicate
      const cleanedTitle = cleanTitle_(title).toLowerCase();
      if (existingTitles.has(cleanedTitle)) {
        processedIds[eventId] = {
          taskId: "preexisting",
          processed: now.toISOString(),
        };
        Logger.log("Skipped duplicate: " + title);
        continue;
      }

      // Create the Google Task
      const task = createTaskFromEvent_(event, taskListId);
      if (task) {
        processedIds[eventId] = {
          taskId: task.id,
          processed: now.toISOString(),
        };
        newTaskCount++;
        Logger.log("Created task: " + event.getTitle());
      }
    }
  }

  // Process the next occurrence for each recurring series
  for (const [seriesId, info] of Object.entries(nextOccurrenceBySeriesId)) {
    const event = info.event;
    const eventId = info.eventId;

    // Skip if this specific occurrence was already processed
    if (processedIds[eventId]) continue;

    const title = event.getTitle();
    const cleanedTitle = cleanTitle_(title).toLowerCase();

    if (existingTitles.has(cleanedTitle)) {
      processedIds[eventId] = {
        taskId: "preexisting",
        processed: now.toISOString(),
      };
      Logger.log("Skipped recurring duplicate: " + title);
      continue;
    }

    const task = createTaskFromEvent_(event, taskListId);
    if (task) {
      processedIds[eventId] = {
        taskId: task.id,
        processed: now.toISOString(),
        recurring: true,
        seriesId: seriesId,
      };
      // Track this series as having an active task
      recurringSeriesActive[seriesId] = {
        taskId: task.id,
        eventId: eventId,
        completed: false,
      };
      newTaskCount++;
      Logger.log("Created task (next occurrence): " + event.getTitle() +
        " [" + info.start.toLocaleDateString() + "]");
    }
  }

  props.setProperty("recurringSeriesActive", JSON.stringify(recurringSeriesActive));

  // Clean up old entries (older than 180 days) to prevent property bloat
  cleanupProcessedIds_(processedIds);

  props.setProperty("processedEventIds", JSON.stringify(processedIds));
  props.setProperty("lastRunTime", now.toISOString());

  Logger.log(`Processed ${events.length} events, created ${newTaskCount} new tasks`);
}

// =============================================================
// Reverse sync: Mark completed tasks on calendar
// =============================================================
function syncCompletedTasks() {
  if (!CONFIG.MARK_COMPLETED_ON_CALENDAR) return;

  const props = PropertiesService.getScriptProperties();
  const taskListId = getOrCreateTaskList_(CONFIG.TASK_LIST_NAME);
  const processedIds = JSON.parse(props.getProperty("processedEventIds") || "{}");
  const recurringSeriesActive = JSON.parse(props.getProperty("recurringSeriesActive") || "{}");
  const calendar = CalendarApp.getCalendarById(CONFIG.FAMILY_CALENDAR_ID);

  if (!calendar) return;

  // Fetch completed tasks
  const completedTasks = Tasks.Tasks.list(taskListId, {
    showCompleted: true,
    showHidden: true,
  });

  if (!completedTasks.items) return;

  const completedTaskIds = new Set(
    completedTasks.items
      .filter((t) => t.status === "completed")
      .map((t) => t.id)
  );

  let updatedCount = 0;

  for (const [eventId, info] of Object.entries(processedIds)) {
    if (!info.taskId || info.taskId === "preexisting" || info.markedComplete) continue;
    if (!completedTaskIds.has(info.taskId)) continue;

    // For recurring events: mark the series as completed so next
    // occurrence gets picked up on the next processCalendarEvents run
    if (info.recurring && info.seriesId) {
      const seriesInfo = recurringSeriesActive[info.seriesId];
      if (seriesInfo && !seriesInfo.completed) {
        seriesInfo.completed = true;
        Logger.log("Recurring series released for next occurrence: " + info.seriesId);
      }
    }

    // Update the calendar event (for both recurring and non-recurring)
    try {
      const event = calendar.getEventById(eventId);
      if (!event) {
        info.markedComplete = true;
        continue;
      }

      const title = event.getTitle();

      // Skip if already marked complete
      if (isMarkedComplete_(title)) {
        info.markedComplete = true;
        continue;
      }

      // For recurring events: don't change title or color — both propagate
      // to the entire series. Only update the description for this occurrence.
      if (info.recurring) {
        const desc = event.getDescription() || "";
        if (!desc.includes("\u2713 Completed")) {
          const dateStr = (event.isAllDayEvent()
            ? event.getAllDayStartDate()
            : event.getStartTime()).toLocaleDateString();
          event.setDescription("\u2713 Completed on " + new Date().toLocaleDateString() +
            (desc ? "\n\n" + desc : ""));
        }
        info.markedComplete = true;
        updatedCount++;
        Logger.log("Marked recurring occurrence complete (description only): " + title);
      } else {
        // Non-recurring: update title and color
        const newTitle = markTitleComplete_(title);
        event.setTitle(newTitle);

        if (CONFIG.COMPLETED_COLOR) {
          event.setColor(CONFIG.COMPLETED_COLOR);
        }

        info.markedComplete = true;
        updatedCount++;
        Logger.log("Marked complete on calendar: " + title + " → " + newTitle);
      }
    } catch (e) {
      Logger.log("Error updating event " + eventId + ": " + e.message);
    }
  }

  if (updatedCount > 0) {
    props.setProperty("processedEventIds", JSON.stringify(processedIds));
    props.setProperty("recurringSeriesActive", JSON.stringify(recurringSeriesActive));
    Logger.log(`Marked ${updatedCount} events as completed on calendar`);
  }
}

// =============================================================
// Reverse bridge: Tasks → Calendar
// =============================================================
// When you create a task in org under the Family heading and
// org-gtasks pushes it to Google Tasks, this function creates
// a corresponding calendar event so family gets email reminders.

function syncTasksToCalendar() {
  if (!CONFIG.TASKS_TO_CALENDAR) return;

  const props = PropertiesService.getScriptProperties();
  const taskListId = getOrCreateTaskList_(CONFIG.TASK_LIST_NAME);
  const calendar = CalendarApp.getCalendarById(CONFIG.FAMILY_CALENDAR_ID);

  if (!calendar) {
    Logger.log("ERROR: Calendar not found for reverse sync");
    return;
  }

  // Track which tasks already have calendar events
  // processedIds maps eventId → {taskId, ...}
  // We need the reverse: taskId → eventId
  const processedIds = JSON.parse(props.getProperty("processedEventIds") || "{}");
  const taskToEvent = JSON.parse(props.getProperty("taskToEventIds") || "{}");

  // Fetch ALL tasks (including completed for subtask mapping)
  const tasksResponse = Tasks.Tasks.list(taskListId, {
    showCompleted: false,
    showHidden: false,
    maxResults: 100,
  });

  if (!tasksResponse.items) return;

  const now = new Date();

  // Separate parent tasks from subtasks
  // Google Tasks API: subtasks have a 'parent' field pointing to parent task ID
  const allTasks = tasksResponse.items;
  const parentTasks = [];
  const subtasksByParent = {};

  for (const task of allTasks) {
    if (task.parent) {
      // This is a subtask
      if (!subtasksByParent[task.parent]) {
        subtasksByParent[task.parent] = [];
      }
      subtasksByParent[task.parent].push(task);
    } else {
      // This is a parent (top-level) task
      parentTasks.push(task);
    }
  }

  // Pre-fetch calendar event titles for duplicate detection
  const future = new Date(now.getTime() + 180 * 24 * 60 * 60 * 1000);
  const existingEvents = calendar.getEvents(now, future);
  const existingEventTitles = new Set();
  for (const ev of existingEvents) {
    existingEventTitles.add(ev.getTitle().toLowerCase());
  }

  let createdCount = 0;

  // Only create calendar events for parent tasks
  // Subtasks become checklist items in the event description
  for (const task of parentTasks) {
    const taskId = task.id;

    // Skip if we already created a calendar event for this task
    if (taskToEvent[taskId]) continue;

    // Skip if this task was originally created FROM a calendar event
    // Check 1: processedIds mapping
    let fromCalendar = false;
    for (const info of Object.values(processedIds)) {
      if (info.taskId === taskId) {
        fromCalendar = true;
        break;
      }
    }
    if (fromCalendar) continue;

    // Check 2: task notes contain a Calendar link (durable marker
    // that survives processedIds cleanup after 180 days)
    if ((task.notes || "").includes("calendar.google.com/calendar/event?eid=")) continue;

    const title = task.title;
    if (!title) continue;

    // Check for duplicate calendar event by title
    const calendarTitle = "TODO: " + title;
    if (existingEventTitles.has(calendarTitle.toLowerCase())) {
      taskToEvent[taskId] = "preexisting";
      Logger.log("Skipped (calendar duplicate): " + title);
      continue;
    }

    // Determine event date from task due date
    let eventDate;
    if (task.due) {
      eventDate = new Date(task.due);
    } else {
      // No due date — create event for tomorrow
      eventDate = new Date(now.getTime() + 24 * 60 * 60 * 1000);
      eventDate.setHours(9, 0, 0, 0);
    }

    // Check for Event-Time in task notes (embedded by org-gtasks advice)
    const taskNotes = task.notes || "";
    const timeMatch = taskNotes.match(/Event-Time:\s*(\d{2}):(\d{2})/);
    let hasExplicitTime = false;

    if (timeMatch) {
      const hours = parseInt(timeMatch[1], 10);
      const minutes = parseInt(timeMatch[2], 10);
      eventDate = new Date(eventDate.getFullYear(), eventDate.getMonth(),
                           eventDate.getDate(), hours, minutes, 0);
      hasExplicitTime = true;
    }

    try {
      let event;

      if (hasExplicitTime) {
        const endDate = new Date(eventDate.getTime() + CONFIG.TASK_EVENT_DURATION_MINUTES * 60 * 1000);
        event = calendar.createEvent(calendarTitle, eventDate, endDate);
      } else if (eventDate.getUTCHours() === 0 && eventDate.getUTCMinutes() === 0) {
        event = calendar.createAllDayEvent(calendarTitle, eventDate);
      } else {
        const endDate = new Date(eventDate.getTime() + CONFIG.TASK_EVENT_DURATION_MINUTES * 60 * 1000);
        event = calendar.createEvent(calendarTitle, eventDate, endDate);
      }

      // Set color
      if (CONFIG.TASK_EVENT_COLOR) {
        event.setColor(CONFIG.TASK_EVENT_COLOR);
      }

      // Build description: parent notes + subtask checklist
      const descParts = [];

      // Parent task notes (strip Event-Time metadata)
      const cleanNotes = taskNotes.replace(/\n?Event-Time:\s*\d{2}:\d{2}\n?/g, "").trim();
      if (cleanNotes) {
        descParts.push(cleanNotes);
      }

      // Subtasks as checklist
      const children = subtasksByParent[taskId];
      if (children && children.length > 0) {
        descParts.push("Subtasks:");
        for (const child of children) {
          const checkbox = child.status === "completed" ? "[x]" : "[ ]";
          const childLine = `${checkbox} ${child.title}`;
          descParts.push(childLine);

          // Mark subtask as handled so it doesn't get its own event
          taskToEvent[child.id] = "subtask-of:" + taskId;
        }
      }

      descParts.push("[Created from Google Tasks via org-gtasks bridge]");
      event.setDescription(descParts.join("\n"));

      // Add email reminders
      if (CONFIG.TASK_EVENT_REMINDER_MINUTES) {
        event.removeAllReminders();
        for (const mins of CONFIG.TASK_EVENT_REMINDER_MINUTES) {
          event.addEmailReminder(mins);
        }
      }

      // Store the mapping
      const eventId = event.getId();
      taskToEvent[taskId] = eventId;

      // Also store in processedIds so the forward sync doesn't re-create a task
      processedIds[eventId] = {
        taskId: taskId,
        processed: now.toISOString(),
        fromTask: true,
      };

      existingEventTitles.add(calendarTitle.toLowerCase());
      createdCount++;
      Logger.log("Created calendar event: " + calendarTitle +
        (children ? " (with " + children.length + " subtasks)" : ""));
    } catch (e) {
      Logger.log("Error creating calendar event for '" + title + "': " + e.message);
    }
  }

  if (createdCount > 0 || Object.keys(taskToEvent).length > 0) {
    props.setProperty("taskToEventIds", JSON.stringify(taskToEvent));
    props.setProperty("processedEventIds", JSON.stringify(processedIds));
    Logger.log(`Created ${createdCount} calendar events from tasks`);
  }
}

// =============================================================
// Sync: Update task deadlines when calendar events change
// =============================================================
// Google Tasks API only stores date (no time), so we can only
// sync the date portion. Time changes on the calendar won't
// affect the task due date unless the date itself changes.
function syncEventChangesToTasks() {
  const props = PropertiesService.getScriptProperties();
  const taskListId = getOrCreateTaskList_(CONFIG.TASK_LIST_NAME);
  const processedIds = JSON.parse(props.getProperty("processedEventIds") || "{}");
  const taskToEvent = JSON.parse(props.getProperty("taskToEventIds") || "{}");
  const calendar = CalendarApp.getCalendarById(CONFIG.FAMILY_CALENDAR_ID);

  if (!calendar) return;

  let updatedCount = 0;
  let dirty = false;

  // --- Forward sync entries: calendar→task (processedIds) ---
  for (const [eventId, info] of Object.entries(processedIds)) {
    if (!info.taskId || info.taskId === "preexisting" || info.markedComplete) continue;

    try {
      const event = calendar.getEventById(eventId);
      if (!event) continue;

      const eventDate = event.isAllDayEvent()
        ? event.getAllDayStartDate()
        : event.getStartTime();
      const eventDateStr = toDateOnlyISO_(eventDate);

      // Skip if we already synced this date
      if (info.lastSyncedDate === eventDateStr) continue;

      // Fetch the task and compare date portion only
      let task;
      try {
        task = Tasks.Tasks.get(taskListId, info.taskId);
      } catch (e) {
        continue; // Task may have been deleted
      }

      const taskDateStr = task.due ? toDateOnlyISO_(new Date(task.due)) : null;

      if (taskDateStr !== eventDateStr) {
        // Tasks API expects RFC 3339 date with T00:00:00.000Z
        Tasks.Tasks.patch({ due: eventDateStr + "T00:00:00.000Z" }, taskListId, info.taskId);
        updatedCount++;
        Logger.log("Updated task deadline: " + (task.title || eventId) +
          " → " + eventDateStr);
      }

      info.lastSyncedDate = eventDateStr;
      dirty = true;
    } catch (e) {
      Logger.log("Error syncing event change " + eventId + ": " + e.message);
    }
  }

  // --- Reverse sync entries: task→calendar (taskToEventIds) ---
  // When a calendar event created from a task has its date changed,
  // sync that date change back to the task
  for (const [taskId, eventId] of Object.entries(taskToEvent)) {
    if (!eventId || eventId === "preexisting" || eventId.startsWith("subtask-of:")) continue;

    try {
      const event = calendar.getEventById(eventId);
      if (!event) continue;

      const eventDate = event.isAllDayEvent()
        ? event.getAllDayStartDate()
        : event.getStartTime();
      const eventDateStr = toDateOnlyISO_(eventDate);

      let task;
      try {
        task = Tasks.Tasks.get(taskListId, taskId);
      } catch (e) {
        continue;
      }

      const taskDateStr = task.due ? toDateOnlyISO_(new Date(task.due)) : null;

      if (taskDateStr !== eventDateStr) {
        Tasks.Tasks.patch({ due: eventDateStr + "T00:00:00.000Z" }, taskListId, taskId);
        updatedCount++;
        Logger.log("Updated task deadline (from reverse-sync event): " +
          (task.title || taskId) + " → " + eventDateStr);
      }
    } catch (e) {
      Logger.log("Error syncing reverse event change for task " + taskId + ": " + e.message);
    }
  }

  if (dirty || updatedCount > 0) {
    props.setProperty("processedEventIds", JSON.stringify(processedIds));
    Logger.log(`Updated ${updatedCount} task deadlines from calendar changes`);
  }
}

/**
 * Extract date-only string (YYYY-MM-DD) from a Date object.
 * Uses local date to avoid timezone-shift issues with all-day events.
 */
function toDateOnlyISO_(date) {
  const y = date.getFullYear();
  const m = String(date.getMonth() + 1).padStart(2, "0");
  const d = String(date.getDate()).padStart(2, "0");
  return y + "-" + m + "-" + d;
}

// =============================================================
// Combined run (called by trigger)
// =============================================================
function runAll() {
  processCalendarEvents();
  syncTasksToCalendar();
  syncCompletedTasks();
  syncEventChangesToTasks();
}

// =============================================================
// Filter logic
// =============================================================
function shouldCreateTask_(event) {
  // Never create tasks from already-completed events
  if (isMarkedComplete_(event.getTitle())) return false;

  // Never create tasks from events whose color is the completed color
  if (CONFIG.COMPLETED_COLOR && event.getColor() === CONFIG.COMPLETED_COLOR) return false;

  switch (CONFIG.FILTER_MODE) {
    case "all":
      return true;

    case "color":
      const color = event.getColor();
      return CONFIG.TASK_COLORS.includes(color);

    case "keyword":
      const title = event.getTitle().toLowerCase();
      return CONFIG.TASK_KEYWORDS.some((kw) =>
        title.startsWith(kw.toLowerCase())
      );

    case "allday":
      return event.isAllDayEvent();

    default:
      Logger.log("Unknown filter mode: " + CONFIG.FILTER_MODE);
      return false;
  }
}

// =============================================================
// Duplicate and completion detection
// =============================================================

/**
 * Check if a title indicates the event is already marked complete.
 * Catches: "✓ ...", "DONE: ...", "✅ ..."
 */
function isMarkedComplete_(title) {
  const t = title.trim();
  return (
    t.startsWith("\u2713 ") ||
    t.startsWith("\u2705 ") ||
    t.toLowerCase().startsWith("done:") ||
    t.toLowerCase().startsWith("[done]")
  );
}

/**
 * Transform a title to its completed form.
 * - "TODO: Fix sink" → "DONE: Fix sink"
 * - "T: Fix sink" → "DONE: Fix sink"
 * - "TASK: Fix sink" → "DONE: Fix sink"
 * - "Fix sink" → "✓ Fix sink"
 */
function markTitleComplete_(title) {
  for (const kw of CONFIG.TASK_KEYWORDS) {
    if (title.toLowerCase().startsWith(kw.toLowerCase())) {
      return "DONE: " + title.substring(kw.length).trim();
    }
  }
  return "\u2713 " + title;
}

/**
 * Extract the series ID from a recurring event's ID.
 * Google Calendar event IDs for recurring instances look like:
 *   "baseEventId_20260320T090000Z" (with occurrence timestamp)
 * The series ID is the part before the underscore + date suffix.
 */
function getSeriesId_(eventId) {
  // Match pattern: base_YYYYMMDDTHHMMSSZ at the end
  const match = eventId.match(/^(.+)_\d{8}T\d{6}Z/);
  return match ? match[1] : eventId;
}

/**
 * Fetch existing task titles from the list in a single API call.
 * Returns a Set of lowercase titles for fast lookup.
 * @param {string} taskListId - The task list to query
 * @param {boolean} includeCompleted - If false, only return titles of active tasks
 */
function getExistingTaskTitles_(taskListId, includeCompleted) {
  if (includeCompleted === undefined) includeCompleted = true;
  const titles = new Set();
  try {
    const tasks = Tasks.Tasks.list(taskListId, {
      showCompleted: includeCompleted,
      showHidden: includeCompleted,
      maxResults: 100,
    });
    if (tasks.items) {
      for (const t of tasks.items) {
        if (includeCompleted || t.status !== "completed") {
          if (t.title) titles.add(t.title.toLowerCase());
        }
      }
    }
  } catch (e) {
    Logger.log("Error fetching existing tasks: " + e.message);
  }
  return titles;
}

// =============================================================
// Task creation
// =============================================================
function createTaskFromEvent_(event, taskListId) {
  const title = cleanTitle_(event.getTitle());
  const dueDate = event.isAllDayEvent()
    ? event.getAllDayStartDate()
    : event.getStartTime();

  // Build notes with event details
  const notes = buildTaskNotes_(event);

  const taskResource = {
    title: title,
    notes: notes,
    due: dueDate.toISOString(),
  };

  try {
    return Tasks.Tasks.insert(taskResource, taskListId);
  } catch (e) {
    Logger.log("Error creating task for '" + title + "': " + e.message);
    return null;
  }
}

function cleanTitle_(title) {
  // Remove keyword prefixes if present
  for (const kw of CONFIG.TASK_KEYWORDS) {
    if (title.toLowerCase().startsWith(kw.toLowerCase())) {
      return title.substring(kw.length).trim();
    }
  }
  return title;
}

function buildTaskNotes_(event) {
  const parts = [];

  // Description
  const desc = event.getDescription();
  if (desc && desc.trim()) {
    parts.push(desc.trim());
  }

  // Location
  const location = event.getLocation();
  if (location && location.trim()) {
    parts.push("Location: " + location.trim());
  }

  // Calendar event link
  const eventId = event.getId();
  const calendarLink =
    "https://calendar.google.com/calendar/event?eid=" +
    Utilities.base64Encode(eventId.split("@")[0] + " " + CONFIG.FAMILY_CALENDAR_ID);
  parts.push("Calendar: " + calendarLink);

  return parts.join("\n\n");
}

// =============================================================
// Task list management
// =============================================================
function getOrCreateTaskList_(name) {
  const taskLists = Tasks.Tasklists.list();
  if (taskLists.items) {
    for (const list of taskLists.items) {
      if (list.title === name) {
        return list.id;
      }
    }
  }

  // Create the task list
  const newList = Tasks.Tasklists.insert({ title: name });
  Logger.log("Created task list: " + name);
  return newList.id;
}

// =============================================================
// Maintenance
// =============================================================
function cleanupProcessedIds_(processedIds) {
  const cutoff = new Date(Date.now() - 180 * 24 * 60 * 60 * 1000);
  for (const [eventId, info] of Object.entries(processedIds)) {
    if (new Date(info.processed) < cutoff) {
      delete processedIds[eventId];
    }
  }
}

// =============================================================
// Trigger management
// =============================================================

/**
 * Run this function ONCE to set up the 15-minute trigger.
 * Go to Run → setupTrigger in the Apps Script editor.
 */
function setupTrigger() {
  // Remove any existing triggers for this project
  const triggers = ScriptApp.getProjectTriggers();
  for (const trigger of triggers) {
    if (trigger.getHandlerFunction() === "runAll") {
      ScriptApp.deleteTrigger(trigger);
    }
  }

  // Create new 15-minute trigger
  ScriptApp.newTrigger("runAll")
    .timeBased()
    .everyMinutes(15)
    .create();

  Logger.log("Trigger set up: runAll every 15 minutes");
}

/**
 * Run this to remove the trigger and stop the script.
 */
function removeTrigger() {
  const triggers = ScriptApp.getProjectTriggers();
  for (const trigger of triggers) {
    if (trigger.getHandlerFunction() === "runAll") {
      ScriptApp.deleteTrigger(trigger);
    }
  }
  Logger.log("All runAll triggers removed");
}

// =============================================================
// Utility: Manual test run
// =============================================================

/**
 * Run this to test the script manually and see logs.
 * Check View → Execution log for output.
 */
function testRun() {
  Logger.log("=== TEST RUN ===");
  Logger.log("Calendar ID: " + CONFIG.FAMILY_CALENDAR_ID);
  Logger.log("Filter mode: " + CONFIG.FILTER_MODE);
  Logger.log("Task list: " + CONFIG.TASK_LIST_NAME);

  const calendar = CalendarApp.getCalendarById(CONFIG.FAMILY_CALENDAR_ID);
  if (!calendar) {
    Logger.log("ERROR: Calendar not found! Check FAMILY_CALENDAR_ID");
    return;
  }
  Logger.log("Calendar found: " + calendar.getName());

  // Show upcoming events
  const now = new Date();
  const future = new Date(now.getTime() + 30 * 24 * 60 * 60 * 1000);
  const events = calendar.getEvents(now, future);
  Logger.log("Found " + events.length + " events in next 30 days:");

  for (const event of events) {
    const color = event.getColor();
    const allDay = event.isAllDayEvent();
    const wouldMatch = shouldCreateTask_(event);
    Logger.log(
      `  ${wouldMatch ? "MATCH" : "skip "} | ${event.getTitle()} | color=${color || "default"} | allDay=${allDay}`
    );
  }

  Logger.log("=== Running processCalendarEvents ===");
  processCalendarEvents();
  Logger.log("=== Running syncTasksToCalendar ===");
  syncTasksToCalendar();
  Logger.log("=== Running syncCompletedTasks ===");
  syncCompletedTasks();
  Logger.log("=== Running syncEventChangesToTasks ===");
  syncEventChangesToTasks();
  Logger.log("=== TEST COMPLETE ===");
}

/**
 * Run this to reset the script state and reprocess everything.
 */
function resetState() {
  const props = PropertiesService.getScriptProperties();
  props.deleteProperty("lastRunTime");
  props.deleteProperty("processedEventIds");
  props.deleteProperty("taskToEventIds");
  props.deleteProperty("recurringSeriesActive");
  Logger.log("State reset. Next run will process events from the last " +
    CONFIG.INITIAL_LOOKBACK_DAYS + " days.");
}
