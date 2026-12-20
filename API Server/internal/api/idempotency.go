package api

import (
	"context"
	"crypto/sha256"
	"encoding/base32"
	"net/http"
	"strings"

	"smsgateway/apiserver/internal/pb"
)

// headerIdempotencyKey names one event on the phone. The phone repeats a report
// until it sees an answer, so the same event can arrive more than once; a header
// rather than a body field because servers that predate it refuse unknown fields.
const headerIdempotencyKey = "Idempotency-Key"

// createReported stores something a phone reports, once per Idempotency-Key. The
// second result is true when the record was already there, in which case its
// webhooks have fired too. A report without a key is always stored.
func (s *Server) createReported(r *http.Request, collection string, device, fields pb.Record, atts []attachment) (pb.Record, bool, error) {
	key := r.Header.Get(headerIdempotencyKey)
	if key == "" {
		rec, err := s.createWithAttachments(r.Context(), collection, fields, atts)
		return rec, false, err
	}

	// Seen through even if the phone hangs up: storing the record but not firing
	// its webhooks could not be made up for, as the repeat is taken for done.
	ctx := context.WithoutCancel(r.Context())
	deviceID := asString(device["id"])
	id := deliveryID(deviceID, key)
	fields["id"] = id
	rec, err := s.createWithAttachments(ctx, collection, fields, atts)
	if err == nil {
		return rec, false, nil
	}
	// PocketBase refuses a taken id as it would any invalid field, so look.
	if existing, gerr := s.pb.GetOne(ctx, collection, id); gerr == nil && asString(existing["device"]) == deviceID {
		return existing, true, nil
	}
	return nil, false, err
}

// deliveryID derives a record id from an event's key. The id being the same for
// a repeat is what makes PocketBase refuse it, however close together the two
// arrive, with no extra field or index to add to existing databases.
func deliveryID(deviceID, key string) string {
	sum := sha256.Sum256([]byte(deviceID + "\x00" + key))
	return strings.ToLower(base32.StdEncoding.EncodeToString(sum[:]))[:15] // [a-z2-7], 75 bits
}
