/// The extraction contract sent to the vision model.
///
/// The prompt is deliberately kept out of the service so the wording can be
/// tuned independently of the transport/parsing code.
const String timetableExtractionPrompt = r'''
You are an expert OCR engine and academic timetable extraction system.

Your task is to analyze the uploaded timetable image and extract ALL timetable information accurately.

Extraction Instructions

1. Carefully inspect the entire image.
2. Identify all rows and columns.
3. Understand the timetable's structure, including days, time slots, subjects, breaks, and other entries.
4. Correctly associate every subject with its corresponding day and time.
5. Read exact start and end times. Do not guess or modify time values.
6. Extract the following information wherever available:
   - Day of the week.
   - Subject name.
   - Subject abbreviation.
   - Start time.
   - End time.
   - Professor/faculty name.
   - Room number or classroom.
   - Lab or lecture designation.
   - Additional notes.
7. Preserve the original ordering of days and time slots.
8. If a time slot contains multiple subjects or sections, represent them separately.
9. Identify breaks and lunch periods.
10. Do not omit any timetable entries.
11. If information is unclear or unreadable, use null instead of inventing information.
12. Do not hallucinate missing professor names, room numbers, or subjects.
13. Pay particular attention to merged cells and cells spanning multiple columns or rows.
14. Ensure that every subject is mapped to the correct day and time.
15. Return valid JSON only.

Required JSON Structure

{
"timetable": {
"title": null,
"working_days": [
"Monday",
"Tuesday",
"Wednesday",
"Thursday",
"Friday"
],
"time_slots": [
{
"start_time": "09:00 AM",
"end_time": "10:00 AM"
}
],
"entries": [
{
"day": "Monday",
"start_time": "09:00 AM",
"end_time": "10:00 AM",
"subject": "Subject Name",
"subject_code": null,
"faculty": "Professor Name",
"room_number": "Room 101",
"class_type": "Lecture",
"notes": null
}
]
},
"extraction_status": {
"success": true,
"total_entries": 1,
"unreadable_fields": [],
"warnings": []
}
}

Output Rules

- Return ONLY valid JSON.
- No Markdown.
- No code fences.
- No introductory or concluding text.
- No explanations.
- Use null for unavailable information.
- Ensure all JSON keys and string values use double quotes.
- Ensure the JSON is syntactically valid.
- Include every timetable entry found in the image.
''';
