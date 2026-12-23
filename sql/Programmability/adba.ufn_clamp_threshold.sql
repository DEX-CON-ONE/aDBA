-- =============================================================================
-- adba.ufn_clamp_threshold — static floor/ceiling guard (ADR-012 §b)
-- =============================================================================
-- Clamp a raw threshold value into the configured [floor, ceiling] band. A NULL
-- floor or ceiling means "unbounded on that side". A NULL input value passes
-- through unchanged (no baseline -> caller decides the fallback).
--
-- This is the deterministic safety net referenced by adba.ufn_dynamic_threshold:
-- a sparse or pathological baseline can never emit a threshold outside the static
-- guard (e.g. free-space alerting must never relax below a hard safety floor).
--
-- WITH SCHEMABINDING + no data access -> deterministic & cheap.
-- =============================================================================
CREATE FUNCTION [adba].[ufn_clamp_threshold]
(
    @value   FLOAT (53),
    @floor   FLOAT (53),
    @ceiling FLOAT (53)
)
RETURNS FLOAT (53)
WITH SCHEMABINDING
AS
BEGIN
    IF @value IS NULL
        RETURN NULL;

    IF @floor IS NOT NULL AND @value < @floor
        SET @value = @floor;

    IF @ceiling IS NOT NULL AND @value > @ceiling
        SET @value = @ceiling;

    RETURN @value;
END;
GO
