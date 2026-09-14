package gmaps

import (
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/require"
)

// sparseArr builds a []any of length n with only the given indexes populated,
// mirroring how Google's place payload is mostly nil padding.
func sparseArr(n int, vals map[int]any) []any {
	arr := make([]any, n)
	for i, v := range vals {
		arr[i] = v
	}

	return arr
}

// reviewEl builds one review element in the shape parseReviews expects:
// name/profile picture at el[1][4][5], relative age at el[1][6], rating at
// el[2][0][0] and the review text at el[2][15][0][0].
func reviewEl(name, pic, when string, rating float64, text string) []any {
	return sparseArr(4, map[int]any{
		1: sparseArr(7, map[int]any{
			4: sparseArr(6, map[int]any{
				5: []any{name, pic},
			}),
			6: when,
		}),
		2: sparseArr(16, map[int]any{
			0:  []any{rating},
			15: []any{[]any{text}},
		}),
	})
}

// placePayload wraps review elements the way the live place payload nests
// them: darray[175][9][0][0] is the review list, and each entry of that list
// holds the review element at index 0.
func placePayload(els ...[]any) []any {
	list := make([]any, 0, len(els))
	for _, el := range els {
		list = append(list, []any{el})
	}

	darray := sparseArr(176, map[int]any{
		175: sparseArr(10, map[int]any{
			9: []any{[]any{list}},
		}),
	})

	return sparseArr(7, map[int]any{6: darray})
}

// Reviews used to arrive only from the /maps/rpc/listugcposts endpoint, which
// now returns 403. This pins the replacement source: the place payload the
// scraper already downloads.
func TestEntryFromJSONParsesReviewsFromPlacePayload(t *testing.T) {
	t.Parallel()

	raw, err := json.Marshal(placePayload(
		reviewEl("Dominik", "https://lh3.googleusercontent.com/a/pic1", "Edited a week ago", 1, "Long-time member, would not renew."),
		reviewEl("Yelyzaveta", "https://lh3.googleusercontent.com/a/pic2", "3 months ago", 4, "Love the variety of classes."),
	))
	require.NoError(t, err)

	entry, err := EntryFromJSON(raw)
	require.NoError(t, err)
	require.Len(t, entry.UserReviews, 2)

	require.Equal(t, "Dominik", entry.UserReviews[0].Name)
	require.Equal(t, 1, entry.UserReviews[0].Rating)
	require.Equal(t, "Long-time member, would not renew.", entry.UserReviews[0].Description)
	require.Equal(t, "Edited a week ago", entry.UserReviews[0].When)
	require.Equal(t, "https://lh3.googleusercontent.com/a/pic1", entry.UserReviews[0].ProfilePicture)

	require.Equal(t, "Yelyzaveta", entry.UserReviews[1].Name)
	require.Equal(t, 4, entry.UserReviews[1].Rating)
	require.Equal(t, "3 months ago", entry.UserReviews[1].When)
}

// A place with no reviews must still marshal to `[]`, never `null` — the
// user_reviews column is jsonb and the frontend expects an array.
func TestEntryFromJSONReviewsEmptyNotNil(t *testing.T) {
	t.Parallel()

	raw, err := json.Marshal(placePayload())
	require.NoError(t, err)

	entry, err := EntryFromJSON(raw)
	require.NoError(t, err)
	require.NotNil(t, entry.UserReviews)
	require.Empty(t, entry.UserReviews)

	encoded, err := json.Marshal(entry.UserReviews)
	require.NoError(t, err)
	require.Equal(t, "[]", string(encoded))
}

// el[1][6] is populated on every review observed live; el[3][3] carries the
// same string but is sometimes nil, so it only serves as a fallback.
func TestParseReviewsFallsBackToSecondaryWhenField(t *testing.T) {
	t.Parallel()

	el := reviewEl("Adelina", "", "", 1, "Terrible customer service.")
	el[3] = sparseArr(4, map[int]any{3: "2 months ago"})

	got := parseReviews([]any{[]any{el}})
	require.Len(t, got, 1)
	require.Equal(t, "2 months ago", got[0].When)
}

func TestApplyReviewsCap(t *testing.T) {
	t.Parallel()

	reviews := []Review{{Name: "a"}, {Name: "b"}, {Name: "c"}}

	t.Run("zero limit switches reviews off but keeps an empty slice", func(t *testing.T) {
		t.Parallel()

		entry := &Entry{UserReviews: append([]Review(nil), reviews...)}
		applyReviewsCap(entry, 0)
		require.NotNil(t, entry.UserReviews)
		require.Empty(t, entry.UserReviews)
	})

	t.Run("truncates to the cap", func(t *testing.T) {
		t.Parallel()

		entry := &Entry{UserReviews: append([]Review(nil), reviews...)}
		applyReviewsCap(entry, 2)
		require.Len(t, entry.UserReviews, 2)
		require.Equal(t, "a", entry.UserReviews[0].Name)
		require.Equal(t, "b", entry.UserReviews[1].Name)
	})

	t.Run("leaves a shorter list alone and is idempotent", func(t *testing.T) {
		t.Parallel()

		entry := &Entry{UserReviews: append([]Review(nil), reviews...)}
		applyReviewsCap(entry, 10)
		applyReviewsCap(entry, 10)
		require.Len(t, entry.UserReviews, 3)
	})

	t.Run("nil entry does not panic", func(t *testing.T) {
		t.Parallel()

		require.NotPanics(t, func() { applyReviewsCap(nil, 5) })
	})
}

// The image slot must keep real photo URLs, drop the abuse-report links the
// live payload actually puts there, and not panic on a token too short for the
// two-character prefix strip.
func TestParseReviewsShortImageTokenDoesNotPanic(t *testing.T) {
	t.Parallel()

	el := reviewEl("Bob", "", "a week ago", 5, "Nice.")
	// optsI lives at el[2][2][0][1][21][7].
	el[2].([]any)[2] = sparseArr(1, map[int]any{
		0: sparseArr(2, map[int]any{
			1: sparseArr(22, map[int]any{
				21: sparseArr(8, map[int]any{
					7: []any{
						"x", // too short for the prefix strip
						"",
						"//www.google.com/local/content/rap/report?postId=abc", // report link, not a photo
						"//lh3.googleusercontent.com/img",
					},
				}),
			}),
		}),
	})

	require.NotPanics(t, func() {
		got := parseReviews([]any{[]any{el}})
		require.Len(t, got, 1)
		require.Equal(t, []string{"lh3.googleusercontent.com/img"}, got[0].Images)
	})
}
