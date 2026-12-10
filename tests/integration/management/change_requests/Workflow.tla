---------------------------- MODULE Workflow ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Requests, Payloads, MaxRevision, MaxVersion
VARIABLES requests, publications, submissions, submitReply

NoPayload == "no payload"
NoRequest == "no request"
NewRequest ==
    [status |-> "absent", revision |-> 0, base |-> 0,
     submitted |-> NoPayload, draft |-> NoPayload, decisions |-> <<>>]
LiveVersion == Len(publications)
Terminal == {"applied", "rejected", "withdrawn"}
Vars == <<requests, publications, submissions, submitReply>>

Init ==
    /\ requests = [q \in Requests |-> NewRequest]
    /\ publications = <<>>
    /\ submissions = <<>>
    /\ submitReply = [turn |-> FALSE, key |-> NoRequest, input |-> NoPayload,
                     result |-> "none", requestId |-> NoRequest]

SubmitResult(q, payload) ==
    CASE requests[q].status = "absent" -> "created"
      [] requests[q].submitted = payload -> "replayed"
      [] OTHER -> "conflict"

Submit(q, payload) ==
    LET result == SubmitResult(q, payload)
    IN /\ submitReply' = [turn |-> ~submitReply.turn, key |-> q, input |-> payload,
                          result |-> result, requestId |-> IF result = "conflict" THEN NoRequest ELSE q]
       /\ UNCHANGED publications
       /\ IF result = "created"
          THEN /\ requests' = [requests EXCEPT ![q] =
                       [NewRequest EXCEPT !.status = "pending", !.revision = 1,
                                          !.base = LiveVersion, !.submitted = payload, !.draft = payload]]
               /\ submissions' = Append(submissions, [request |-> q, payload |-> payload])
          ELSE UNCHANGED <<requests, submissions>>

AtRevision(q, expected, states) ==
    /\ requests[q].status \in states
    /\ requests[q].revision = expected

Revise(q, expected, state, draft) ==
    /\ AtRevision(q, expected, {state})
    /\ expected < MaxRevision
    /\ requests' = [requests EXCEPT ![q].status = "pending",
                   ![q].revision = expected + 1,
                   ![q].draft = draft,
                   ![q].base = IF state = "stale" THEN LiveVersion ELSE @]
    /\ UNCHANGED publications

Decide(q, expected, outcome) ==
    requests' = [requests EXCEPT ![q].status = outcome,
                 ![q].decisions = Append(@, [revision |-> expected, status |-> outcome])]

Approve(q, expected) ==
    /\ AtRevision(q, expected, {"pending"})
    /\ IF requests[q].base # LiveVersion
       THEN /\ requests' = [requests EXCEPT ![q].status = "stale"]
            /\ UNCHANGED publications
       ELSE /\ LiveVersion < MaxVersion
            /\ Decide(q, expected, "applied")
            /\ publications' = Append(publications, [request |-> q, revision |-> expected,
                                                      base |-> requests[q].base, draft |-> requests[q].draft])

Reject(q, expected) ==
    /\ AtRevision(q, expected, {"pending"})
    /\ Decide(q, expected, "rejected")
    /\ UNCHANGED publications

Withdraw(q, expected) ==
    /\ AtRevision(q, expected, {"pending", "stale"})
    /\ Decide(q, expected, "withdrawn")
    /\ UNCHANGED publications

DirectWrite ==
    /\ LiveVersion < MaxVersion
    /\ publications' = Append(publications, [request |-> "direct", revision |-> 0,
                                              base |-> LiveVersion, draft |-> NoPayload])
    /\ UNCHANGED requests

SubmitCommand ==
    \E q \in Requests, payload \in Payloads : Submit(q, payload)

WithoutSubmit(action) ==
    action /\ UNCHANGED <<submissions, submitReply>>

ReviseRejectOrWithdraw ==
    \E q \in Requests, expected \in 1..MaxRevision :
        \/ \E draft \in Payloads, state \in {"pending", "stale"} : Revise(q, expected, state, draft)
        \/ Reject(q, expected)
        \/ Withdraw(q, expected)

Next ==
    \/ SubmitCommand
    \/ WithoutSubmit(ReviseRejectOrWithdraw)
    \/ \E q \in Requests, expected \in 1..MaxRevision : WithoutSubmit(Approve(q, expected))
    \/ WithoutSubmit(DirectWrite)
    \/ UNCHANGED Vars

Spec == Init /\ [][Next]_Vars

InNext(action) == action /\ Next

RangeOf(seq) == {seq[i] : i \in DOMAIN seq}

OneDecisionAtReviewedRevision ==
    \A q \in Requests :
        LET request == requests[q]
        IN /\ Len(request.decisions) = IF request.status \in Terminal THEN 1 ELSE 0
           /\ \A d \in RangeOf(request.decisions) :
               /\ d.revision = request.revision
               /\ d.status = request.status

OnlyApprovalsPublish ==
    /\ \A v \in 1..LiveVersion : publications[v].base = v - 1
    /\ \A q \in Requests :
        LET versions == {v \in 1..LiveVersion : publications[v].request = q}
        IN /\ Cardinality(versions) = IF requests[q].status = "applied" THEN 1 ELSE 0
           /\ \A v \in versions : publications[v].revision = requests[q].revision

PublicationTransitionIsAuthorized ==
    /\ Len(publications') \in LiveVersion..(LiveVersion + 1)
    /\ SubSeq(publications', 1, LiveVersion) = publications
    /\ IF Len(publications') = LiveVersion + 1
       THEN
        LET publication == publications'[LiveVersion + 1]
            q == publication.request
        IN IF q = "direct"
           THEN UNCHANGED <<requests, submissions, submitReply>>
           ELSE /\ q \in Requests
                /\ requests[q].status = "pending"
                /\ requests'[q].status = "applied"
                /\ requests[q].base = LiveVersion
                /\ requests[q].revision = publication.revision
                /\ requests[q].draft = publication.draft
       ELSE TRUE

OnlyDirectWritesOrReviewedApprovalsPublish ==
    /\ publications = <<>>
    /\ [][PublicationTransitionIsAuthorized]_Vars

NonApprovalsLeaveServingStateAlone ==
    [][(SubmitCommand \/ ReviseRejectOrWithdraw) => UNCHANGED publications]_Vars

RequestHistoryTransitionIsValid ==
    \A q \in Requests :
        LET before == requests[q]
            after == requests'[q]
        IN /\ after.revision \in before.revision..(before.revision + 1)
           /\ (after.revision = before.revision => after.draft = before.draft /\ after.base = before.base)
           /\ (before.status \in Terminal => after = before)

RevisionsAndDecisionsStayBound ==
    [][RequestHistoryTransitionIsValid]_Vars

RequestsStayIndependent ==
    [][Cardinality({q \in Requests : requests'[q] # requests[q]}) <= 1]_Vars

StaleApprovalMarksRequest ==
    \A q \in Requests :
        LET current == requests[q]
            attempt == InNext(WithoutSubmit(Approve(q, current.revision)))
            marked == /\ requests' = [requests EXCEPT ![q].status = "stale"]
                      /\ UNCHANGED <<publications, submissions, submitReply>>
        IN (current.status = "pending" /\ current.base # LiveVersion) =>
           /\ ENABLED (attempt /\ marked)
           /\ ~ENABLED (attempt /\ ~marked)

CommandsAreAdmittedAtReviewedRevision ==
    \A q \in Requests, expected \in 1..MaxRevision :
        LET current == requests[q]
            exact == expected = current.revision
            pending == current.status = "pending"
            open == current.status \in {"pending", "stale"}
        IN /\ (ENABLED InNext(WithoutSubmit(Approve(q, expected)))) =
                  (exact /\ pending /\ (current.base # LiveVersion \/ LiveVersion < MaxVersion))
           /\ (ENABLED InNext(WithoutSubmit(Reject(q, expected)))) = (exact /\ pending)
           /\ (ENABLED InNext(WithoutSubmit(Withdraw(q, expected)))) = (exact /\ open)
           /\ \A state \in {"pending", "stale"}, draft \in Payloads :
               (ENABLED InNext(WithoutSubmit(Revise(q, expected, state, draft)))) =
                   (exact /\ current.status = state /\ expected < MaxRevision)

FreshApprovalApplies ==
    \A q \in Requests :
        LET current == requests[q]
            attempt == InNext(WithoutSubmit(Approve(q, current.revision)))
            applied == /\ requests'[q].status = "applied"
                       /\ Len(publications') = LiveVersion + 1
                       /\ publications'[LiveVersion + 1].request = q
        IN (current.status = "pending" /\ current.base = LiveVersion /\ LiveVersion < MaxVersion) =>
           /\ ENABLED (attempt /\ applied)
           /\ ~ENABLED (attempt /\ ~applied)

DirectWriteAdvancesVersion ==
    LET attempt == InNext(WithoutSubmit(DirectWrite))
        wrote == /\ Len(publications') = LiveVersion + 1
                 /\ publications'[LiveVersion + 1].request = "direct"
    IN /\ (ENABLED (attempt /\ wrote)) = (LiveVersion < MaxVersion)
       /\ ~ENABLED (attempt /\ ~wrote)

RevisionWasSaved(q, state, draft) ==
    LET current == requests[q]
        after == requests'[q]
    IN /\ after.status = "pending"
       /\ after.revision = current.revision + 1
       /\ after.draft = draft
       /\ after.base = IF state = "stale" THEN LiveVersion ELSE current.base

DecisionWasSaved(q, revision, outcome) ==
    LET after == requests'[q]
    IN /\ after.status = outcome
       /\ after.revision = revision
       /\ after.decisions = <<[revision |-> revision, status |-> outcome]>>

OpenRequestCommandsHaveEffect ==
    \A q \in Requests :
        LET revision == requests[q].revision
        IN /\ ~ENABLED (Reject(q, revision) /\ ~DecisionWasSaved(q, revision, "rejected"))
           /\ ~ENABLED (Withdraw(q, revision) /\ ~DecisionWasSaved(q, revision, "withdrawn"))
           /\ \A state \in {"pending", "stale"}, draft \in Payloads :
               ~ENABLED (Revise(q, revision, state, draft) /\ ~RevisionWasSaved(q, state, draft))

AnswersSubmit(q, payload, result, requestId) ==
    /\ submitReply'.turn # submitReply.turn
    /\ submitReply'.key = q
    /\ submitReply'.input = payload
    /\ submitReply'.result = result
    /\ submitReply'.requestId = requestId

ExistingSubmitRepliesWithoutWriting ==
    \A q \in Requests, payload \in Payloads :
        LET attempt == InNext(Submit(q, payload))
            samePayload == payload = requests[q].submitted
            valid == /\ UNCHANGED <<requests, publications, submissions>>
                     /\ IF samePayload
                        THEN AnswersSubmit(q, payload, "replayed", q)
                        ELSE AnswersSubmit(q, payload, "conflict", NoRequest)
        IN requests[q].status # "absent" =>
           /\ ENABLED (attempt /\ valid)
           /\ ~ENABLED (attempt /\ ~valid)

NewSubmitOpensRequest ==
    \A q \in Requests, payload \in Payloads :
        LET attempt == InNext(Submit(q, payload))
            after == requests'[q]
            opened == /\ after.status = "pending"
                      /\ after.revision = 1
                      /\ after.base = LiveVersion
                      /\ after.submitted = payload
                      /\ after.draft = payload
                      /\ submissions' = Append(submissions, [request |-> q, payload |-> payload])
                      /\ AnswersSubmit(q, payload, "created", q)
        IN requests[q].status = "absent" =>
           /\ ENABLED (attempt /\ opened)
           /\ ~ENABLED (attempt /\ ~opened)

SubmissionsKeepOriginalPayload ==
    \A q \in Requests :
        LET issued == {i \in DOMAIN submissions : submissions[i].request = q}
        IN IF requests[q].status = "absent"
           THEN /\ issued = {}
                /\ requests[q].submitted = NoPayload
           ELSE /\ Cardinality(issued) = 1
                /\ \A i \in issued : requests[q].submitted = submissions[i].payload
=========================================================================
