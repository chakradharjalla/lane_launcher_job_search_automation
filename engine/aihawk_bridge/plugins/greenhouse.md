---
name: greenhouse
hosts: [greenhouse.io]
---
The page shows the job and, below it, the form. There is no need to click "Apply": the fields are already on the page. Do not use "Autofill my application", Dropbox or Google Drive.

`#first_name`, `#last_name`, `#email` and `#phone` are the basics. Upload the CV to `#resume`, a file input hidden by CSS. `#cover_letter` is a file too: leave it empty unless it is required.

Questions a company adds have ids such as `#question_39108683002`: find each by its label. A required label ends with a `*`. Many fields look like text but are lists (`role="combobox"`, showing "Select..."), such as `#country` and `#candidate-location`. Each has a "Toggle flyout" button beside it.

Lists (the `role="combobox"` fields) are React-select lists, not `<select>` elements, so browser_select_option fails on them. Typing only filters the options; the value is set when an OPTION is chosen. Per list, in this order, and stop at the first that works:
1. browser_click the field, browser_type a short filter (a country: `United States`; a city: only the city name, `Nashville`; an answer: its first word), then browser_snapshot. The options are `#react-select-<field id>-option-0`, `-option-1`, and so on: browser_click the one whose text matches. Never click `#react-select-<field id>-listbox`: that is the box around the options and chooses nothing.
2. With the field still focused after typing: browser_press_key `ArrowDown`, then `Enter`. When browser_read_text on the field's container says `1 result available for search term <what you typed>`, the filter already holds the one option: press `Enter` once. Do this when the options list is "present but unreadable" and no `#react-select-...-option-N` can be clicked. Never type the same word into the same list a second time: typing again only re-filters.
3. The "Toggle flyout" button beside the field opens the whole list: click it, then click the option by its text.
A chosen list shows its value in a separate element next to the input, and the input's own value stays empty, so an empty input does not mean the list is empty. Check the result with browser_read_text on the field's container (the `div` around the input) and look for the chosen text. A filter that was typed but not chosen is dropped when the focus leaves, so a snapshot after typing that shows the text in the input proves nothing.
An id that starts with a digit (`#430`) is not a valid selector; write it as `[id='430']`, and its options as `[id='react-select-430-option-1']`.
If a list still does not hold its value after those three, leave it, fill every other field first, come back to it once, and if it still fails call finish_form with status blocked and name that field. Do not spend more than three tries on one field.

Gender, ethnicity, veteran and disability questions are lists too (`#gender`, `#hispanic_ethnicity`, `#veteran_status`).

Education can repeat: "Add another" adds a row (`#school--0`, `#degree--0`, `#discipline--0`). Its months are lists (`#start-month--0`) and its years are number fields (`#start-year--0`).

The CV goes to `[aria-labelledby='upload-label-resume'] button`; the input `#resume` is hidden and refuses the file. The send control is `button[type='submit']`. A closed posting sends the browser to the board's own page at `/<company>?error=true`, which says the job is no longer open, in the page's language: call finish_form with status blocked and say the posting is closed.

A field's error goes in an element with the id `<field>-error`, which the field names in `aria-describedby`: after a send that did not go through, read those elements and fix the fields they name.

Pages at boards.greenhouse.io have the same fields and layout, with more questions.

The submit control is the button "Submit application".

After sending: the page usually changes to the employer's confirmation page, which says the organization received the application. The wording is set per job board, so do not look for one exact phrase. The confirmation page is usually at the job's `/confirmation` address. The form still on the page with no error on it is not a confirmation but unknown, as a send can take seconds to leave it; only a validation error or a failure message means rejected.
