package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"

	"smsgateway/apiserver/internal/pb"
)

// writeJSON writes v as a JSON response with the given status code.
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if v == nil {
		return
	}
	if err := json.NewEncoder(w).Encode(v); err != nil {
		log.Printf("writeJSON: %v", err)
	}
}

// errorBody is the standard error envelope.
type errorBody struct {
	Error string `json:"error"`
}

// writeError writes a JSON error response.
func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, errorBody{Error: msg})
}

// writeUpstreamError maps a PocketBase error onto an appropriate HTTP status.
func writeUpstreamError(w http.ResponseWriter, err error) {
	var apiErr *pb.APIError
	if errors.As(err, &apiErr) {
		switch apiErr.Status {
		case http.StatusNotFound:
			writeError(w, http.StatusNotFound, "not found")
		case http.StatusBadRequest:
			writeError(w, http.StatusBadRequest, apiErr.Message)
		case http.StatusForbidden:
			writeError(w, http.StatusForbidden, "forbidden")
		default:
			log.Printf("upstream error: %v (%s)", apiErr, apiErr.Body)
			writeError(w, http.StatusBadGateway, "upstream error")
		}
		return
	}
	log.Printf("internal error: %v", err)
	writeError(w, http.StatusInternalServerError, "internal error")
}

// writePBRelay relays a PocketBase error to the client verbatim (status + raw
// JSON body), so field-level validation errors — a duplicate email, a bad role
// value — reach the panel intact. Falls back to writeUpstreamError otherwise.
func writePBRelay(w http.ResponseWriter, err error) {
	var apiErr *pb.APIError
	if errors.As(err, &apiErr) && apiErr.Body != "" {
		status := apiErr.Status
		if status < 400 {
			status = http.StatusBadGateway
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write([]byte(apiErr.Body))
		return
	}
	writeUpstreamError(w, err)
}

const (
	// maxBody caps an ordinary JSON request.
	maxBody = 1 << 20
	// maxMediaBody caps a request that may carry MMS attachments as base64. It
	// leaves room for several parts of bootstrap.MaxAttachmentSize, which the
	// ordinary cap refused outright: base64 turns 5 MiB into almost 7.
	maxMediaBody = 32 << 20
)

// decodeJSON reads and decodes a JSON request body into v.
func decodeJSON(r *http.Request, v any) error {
	return decodeJSONLimit(r, v, maxBody)
}

// decodeMediaJSON is decodeJSON for the endpoints that accept MMS attachments.
// It writes the error response itself and reports whether to carry on.
func decodeMediaJSON(w http.ResponseWriter, r *http.Request, v any) bool {
	err := decodeJSONLimit(r, v, maxMediaBody)
	if err == nil {
		return true
	}
	var tooBig *http.MaxBytesError
	if errors.As(err, &tooBig) {
		writeError(w, http.StatusRequestEntityTooLarge,
			fmt.Sprintf("request is larger than %d MB; send fewer or smaller attachments", maxMediaBody>>20))
		return false
	}
	writeError(w, http.StatusBadRequest, "invalid request body")
	return false
}

func decodeJSONLimit(r *http.Request, v any, limit int64) error {
	body := http.MaxBytesReader(nil, r.Body, limit)
	defer io.Copy(io.Discard, body)
	dec := json.NewDecoder(body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	return nil
}
