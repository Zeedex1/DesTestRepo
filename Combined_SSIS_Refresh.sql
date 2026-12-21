/*
Combined SSIS transaction refresh - revision 7
MH_Staging -> MH_Datawarehouse
Based on the supplied 11-step SQL extract, screenshot, and latest supplemental attachment and housing-benefit queries supplied in chat.

No views, stored procedures or user-defined functions are created.
All 46 distinct supplied view bodies are incorporated into direct SELECT, INSERT or CTEs.
The legacy staging table names and final destination are retained.
The supplied date-only function is inlined.

IMPORTANT BEFORE RUNNING:
  1. Run once with @ConfirmRefresh = 0 (read-only dependency preflight).
     Review in development. Set @ConfirmRefresh = 1 only when ready.
  2. This script performs destructive refreshes (DROP/SELECT INTO),
     truncates Current_Year and Inter3, replaces current-year rows in Inter6_New,
     and replaces the warehouse output. DROP/SELECT INTO does not retain
     existing constraints, grants or indexes other than those explicitly recreated.
  3. MH_Datawarehouse.dbo.Time_Fin_Calendar and the static physical table
     MH_Datawarehouse.dbo.Time_Fin_Calendar_Pre_2003_Imported are read directly.
     Neither is created, refreshed or modified. The pre-2003 records are
     still combined with the main calendar only where the original query
     requires them, using the original UNION.
     Time_Fin_Calendar_Latest_Week_All_Years and Time_Fin_Cal_YTD_Calc
     are calculated as CTEs from the main calendar, using the newly supplied
     definitions. Neither separate object is needed.
     Other source/staging objects remain in MH_Staging.dbo.
  4. All 46 supplied view definitions, including housing-benefit history and
     claimant calculations, are fully inlined. No supplied intermediate view
     is directly referenced. Existing scalar functions Test_Date and Weekly_Eqv
     are called in MH_Datawarehouse.dbo, per your confirmation.
     HB_HISTORY_2007_Plus is calculated from the source dbo.HB_HISTORY and
     dbo.Accounts, using the original next-award/end-date and 2007 cutoff rules.
     Award_Next_Date - 1 is expressed as DATEADD(day, -1, Award_Next_Date)
     for compatibility with date as well as datetime data types.
     Source/staging tables, the existing financial calendar objects, and
     history/destination tables must exist with the expected schemas and data.
     This version assumes these direct source relations are base tables or
     intentionally retained warehouse objects. It does not need the 46 views
     supplied in this conversation. Preflight checks existence, not contents.
     No new views or user-defined functions are created.
  5. The original non-void INSERT column mapping is preserved. It omits
     Rec_Acc_Holder and SUPPORTPCH_Std despite those fields appearing in the
     source query. Check whether the omission is intentional.
     The void load now has an explicit column list using all source output
     names (including Void_Loss_Std and Void_Loss_Adj); confirm it matches
     the original SSIS data-flow destination mapping.
     Inter6 uses explicit names from its newly supplied query rather than
     relying on column ordinal. Review target columns and data types.
  6. The LYE and current-year YTD staging tables are rebuilt before Inter4
     because their SQL was supplied but explicit refresh calls were not.
     All supplied business rules, cutoffs and arithmetic are retained.
     Current_Year must return exactly one row because Inter6 uses a scalar
     subquery.
  7. A single transaction provides rollback on failure. This can require
     substantial log space and hold locks for a long time.
     Run exclusively, without concurrent ETL or an enclosing transaction.
     SQL Server 2016+ assumed. Not executed against a live SQL Server.
     Compare results with original SSIS output before using in production.
*/
USE [MH_Staging];
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @ConfirmRefresh bit = 0; -- 0 = read-only preflight; 1 = execute refresh.
IF @@TRANCOUNT <> 0
    THROW 51001, 'Run this script without an existing transaction.', 1;
IF DB_ID(N'MH_Datawarehouse') IS NULL
    THROW 51002, 'Required database MH_Datawarehouse is unavailable.', 1;

-- Preflight: supplied database objects must already be present.
DECLARE @Required TABLE (ObjectName sysname NOT NULL);
INSERT INTO @Required (ObjectName)
VALUES
    (N'dbo.Current_Year'),
    (N'dbo.TRANSACTIONS'),
    (N'dbo.SUMMARY_TRANSACTIONS'),
    (N'dbo.DEBIT_DETAILS'),
    (N'dbo.Accounts'),
    (N'dbo.Lookup_Trans_Type_Group'),
    (N'dbo.VOID_DEBIT_DETAILS'),
    (N'dbo.ELEMENT_GROUP_MEMBERS'),
    (N'dbo.ELEMENTS'),
    (N'dbo.RENT_ELEMRATES'),
    (N'dbo.VOID_TRANSACTIONS'),
    (N'dbo.Transactions_Recent_Inter3'),
    (N'dbo.ACCOUNT_BALANCES'),
    (N'dbo.ADMIN_PERIODS'),
    (N'dbo.Transactions_Recent_Inter6_New'),
    (N'dbo.SUMMARY_RENTS'),
    (N'dbo.HB_HISTORY'),
    (N'MH_Datawarehouse.dbo.Time_Fin_Calendar'),
    (N'MH_Datawarehouse.dbo.Time_Fin_Calendar_Pre_2003_Imported');

IF EXISTS (SELECT 1 FROM @Required WHERE OBJECT_ID(ObjectName) IS NULL)
BEGIN
    SELECT ObjectName AS MissingObject
    FROM @Required WHERE OBJECT_ID(ObjectName) IS NULL;
    THROW 51003, 'Required input objects are missing; see the result set.', 1;
END;
IF OBJECT_ID(N'MH_Datawarehouse.dbo.Test_Date', N'FN') IS NULL
   AND OBJECT_ID(N'MH_Datawarehouse.dbo.Test_Date', N'FS') IS NULL
    THROW 51004, 'The existing scalar MH_Datawarehouse.dbo.Test_Date function is required.', 1;
IF OBJECT_ID(N'MH_Datawarehouse.dbo.Weekly_Eqv', N'FN') IS NULL
   AND OBJECT_ID(N'MH_Datawarehouse.dbo.Weekly_Eqv', N'FS') IS NULL
    THROW 51006, 'The existing scalar MH_Datawarehouse.dbo.Weekly_Eqv function is required.', 1;

-- Safe first run: show input object types and stop before any data changes.
IF @ConfirmRefresh <> 1
BEGIN
    SELECT ObjectName,
           CASE WHEN OBJECT_ID(ObjectName, N'U') IS NOT NULL THEN 'User table'
                WHEN OBJECT_ID(ObjectName, N'V') IS NOT NULL THEN 'Existing view'
                ELSE 'Other existing object'
           END AS ObjectType
    FROM @Required
    ORDER BY ObjectName;
    PRINT N'Preflight passed. No data was changed. Set @ConfirmRefresh = 1 only after review.';
    RETURN;
END;

DECLARE @Stage nvarchar(200) = N'Begin refresh';
BEGIN TRY
    BEGIN TRANSACTION;

    -- 01 - Refresh current financial year
    SET @Stage = N'01 - Refresh current financial year';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
TRUNCATE TABLE dbo.Current_Year;
INSERT INTO dbo.Current_Year ([Year])
SELECT     Year
FROM         MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar
WHERE     (Latest_Week = ''Y'');
IF (SELECT COUNT_BIG(*) FROM dbo.Current_Year) <> 1
    OR EXISTS (SELECT 1 FROM dbo.Current_Year WHERE [Year] IS NULL)
    THROW 51005, ''Current year source must return exactly one non-null year.'', 1;
';

    -- 02a - Extract qualifying transactions
    SET @Stage = N'02a - Extract qualifying transactions';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_2007_Plus'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_2007_Plus];
';
    EXEC sys.sp_executesql N'
SELECT TRA_REFNO,
       TRA_DATE,
       TRA_RAC_ACCNO,
       TRA_EFFECTIVE_DATE,
       TRA_STATEMENT_IND,
       TRA_CREATED_BY,
       TRA_INVOICE_IND,
       TRA_SUSP_IND,
       TRA_SORT_SEQUENCE_IND,
       TRA_TRT_CODE,
       TRA_MODIFIED_DATE,
       TRA_MODIFIED_BY,
       TRA_TRS_CODE,
       TRA_VCA_CODE,
       TRA_PMY_CODE,
       TRA_BALANCE_IND,
       TRA_DR,
       TRA_CR,
       TRA_VAT_DR,
       TRA_VAT_CR,
       TRA_PAYMENT_DATE,
       TRA_HDE_CLAIM_NO,
       TRA_BHR_REFNO,
       TRA_BRU_RUN_NO,
       TRA_JOURNO,
       TRA_EXTERNAL_REF,
       TRA_TEXT,
       TRA_RCA_REFNO,
       TRA_HIC_REFNO,
       TRA_SAC_REFNO,
       TRA_EXT_DESCRIPTION,
       TRA_SUSP_PAY_REF,
       TRA_STR_REFNO,
       TRA_APY_POS_PHE_BATCH_REF,
       TRA_APY_POS_SEQNO,
       TRA_DEBIT_EFFECTIVE_DATE,
       TRA_STATEMENT_GPI_RUN_ID,
       TRA_CLIN_REFNO --, Row_Inserted_Date
INTO dbo.[Transactions_2007_Plus]
FROM   dbo.TRANSACTIONS
WHERE  (TRA_DATE >= CONVERT (DATETIME, ''2013-03-31 00:00:00'', 102))
       OR (TRA_EFFECTIVE_DATE >= CONVERT (DATETIME, ''2013-03-31 00:00:00'', 102));
';

    -- 02b - Resolve summary reporting dates
    SET @Stage = N'02b - Resolve summary reporting dates';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter_Rpt_Date1'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter_Rpt_Date1];
';
    EXEC sys.sp_executesql N'
SELECT   TRA_REFNO,
         MAX(Rep_Date) AS Rep_Date
INTO dbo.[Transactions_Inter_Rpt_Date1]
FROM     (SELECT Trans.TRA_REFNO,
                 Trans.TRA_DATE,
                 ISNULL(Credit_Summary.STR_BAL_PERIOD_DATE, Debit_Summary.STR_BAL_PERIOD_DATE) AS Rep_Date
          FROM   dbo.SUMMARY_TRANSACTIONS AS Credit_Summary
                 RIGHT OUTER JOIN
                 dbo.Transactions_2007_Plus AS Trans
                 LEFT OUTER JOIN
                 dbo.SUMMARY_TRANSACTIONS AS Debit_Summary
                 INNER JOIN
                 dbo.DEBIT_DETAILS
                 ON Debit_Summary.STR_REFNO = dbo.DEBIT_DETAILS.DDE_STR_REFNO
                 ON Trans.TRA_REFNO = dbo.DEBIT_DETAILS.DDE_TRA_REFNO
                 ON Credit_Summary.STR_REFNO = Trans.TRA_STR_REFNO
          WHERE  (Debit_Summary.STR_BAL_PERIOD_DATE IS NOT NULL)
                 OR (Credit_Summary.STR_BAL_PERIOD_DATE IS NOT NULL)) AS T1
GROUP BY TRA_REFNO;
';

    -- 02c - Resolve all reporting dates
    SET @Stage = N'02c - Resolve all reporting dates';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter_Rpt_Date2'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter_Rpt_Date2];
';
    EXEC sys.sp_executesql N'
SELECT TRANS.TRA_REFNO,
                         DATEADD(day, DATEDIFF(day, 0, CASE WHEN (TRA_DATE < CONVERT (DATETIME, ''2007-04-01 00:00:00'', 102))
                                       AND (TRA_EFFECTIVE_DATE < CONVERT (DATETIME, ''2007-04-01 00:00:00'', 102)) THEN TRANS.TRA_DATE ELSE isnull (
                                 Rep_Date,
                                 TRA_DATE
                             ) END), 0) AS Rep_Date
INTO dbo.[Transactions_Inter_Rpt_Date2]
FROM   dbo.Transactions_Inter_Rpt_Date1
       RIGHT OUTER JOIN
       dbo.TRANSACTIONS AS TRANS
       ON dbo.Transactions_Inter_Rpt_Date1.TRA_REFNO = TRANS.TRA_REFNO;
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_TRA_REFNO] ON dbo.[Transactions_Inter_Rpt_Date2] ([TRA_REFNO]);
';

    -- 03 - Classify transactions and reporting periods
    SET @Stage = N'03 - Classify transactions and reporting periods';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter1'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter1];
';
    EXEC sys.sp_executesql N'
;WITH Time_Fin_Calendar_Inc_Pre2003 AS (
    SELECT     YearWeek, Year, Week, Weekly_Start_Date, Weekly_End_Date, Monthly_Start_Date, Monthly_End_Date
    FROM         MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar
    UNION
    SELECT     YearWeek, Year, Week, Weekly_Start_Date, Weekly_End_Date, Monthly_Start_Date, Monthly_End_Date
    FROM         MH_Datawarehouse.dbo.[Time_Fin_Calendar_Pre_2003_Imported] AS Time_Fin_Calendar_Pre_2003_Imported
)
SELECT     TRANS.TRA_REFNO, dbo.Accounts.Account_Ref, dbo.Accounts.REN_Code, Trans_Reporting_Date.Rep_Date, TRANS.TRA_EFFECTIVE_DATE, Cal.Year, 
                      Cal.Week, TRANS.TRA_TRT_CODE, TRANS.TRA_TRS_CODE, TRANS.TRA_PMY_CODE, ISNULL(TRANS.TRA_DR, 0) - ISNULL(TRANS.TRA_CR, 0) 
                      AS Amount, CASE WHEN Lookup1.Transaction_Group = ''Debit'' OR
                      (Trans.TRA_TRT_CODE = ''ADJ'' AND Trans.TRA_TRS_CODE <> ''WOFF'') THEN isnull(Trans.TRA_DR, 0) - isnull(Trans.TRA_CR, 0) ELSE 0 END AS Debit, 
                      CASE WHEN Lookup1.Transaction_Group = ''Received'' THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Received, 
                      CASE WHEN Trans.TRA_TRT_CODE = ''ADJ'' AND Trans.TRA_TRS_CODE = ''WOFF'' THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) 
                      ELSE 0 END AS Write_Off, CASE WHEN Lookup1.Transaction_Group = ''Received'' AND 
                      Rep_Date > Accounts.Account_End_Date THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Rec_Former_Acc, 
                      CASE WHEN Lookup1.Transaction_Group = ''Received'' AND (Rep_Date <= Accounts.Account_End_Date OR
                      dbo.Accounts.Account_End_Date IS NULL) THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Rec_Current_Acc, 
                      CASE WHEN Payment_Type = ''Housing Benefit'' THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Rec_HB, 
                      CASE WHEN Payment_Type = ''Supporting_People'' THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Rec_SP, 
                      CASE WHEN Payment_Type = ''Account_Holder'' THEN ISNULL(Trans.TRA_CR, 0) - ISNULL(Trans.TRA_DR, 0) ELSE 0 END AS Rec_Acc_Holder, 
                      TRANS.TRA_DATE, CASE WHEN Lookup1.Debit_Std = ''Y'' THEN isnull(Trans.TRA_DR, 0) - isnull(Trans.TRA_CR, 0) ELSE 0 END AS Debit_Standard, 
                      CASE WHEN Lookup1.Debit_ADJ = ''Y'' OR
                      (Trans.TRA_TRT_CODE = ''ADJ'' AND Trans.TRA_TRS_CODE <> ''WOFF'') THEN isnull(Trans.TRA_DR, 0) - isnull(Trans.TRA_CR, 0) 
                      ELSE 0 END AS Debit_Adjustment, CASE WHEN ISNUMERIC(TRA_TEXT) = 1 AND TRA_TRT_CODE = ''ADJ'' AND 
                      TRA_TRS_CODE = ''NILPA'' THEN CAST(TRA_TEXT AS DECIMAL(10, 2)) ELSE 0 END AS Mortgage_Cost, TRANS.TRA_STR_REFNO
INTO dbo.[Transactions_Inter1]
FROM         Time_Fin_Calendar_Inc_Pre2003 AS Cal CROSS JOIN
                      dbo.TRANSACTIONS AS TRANS INNER JOIN
                      dbo.Accounts ON TRANS.TRA_RAC_ACCNO = dbo.Accounts.RAC_ACCNO INNER JOIN
                      dbo.Lookup_Trans_Type_Group AS Lookup1 ON TRANS.TRA_TRT_CODE = Lookup1.TRT_CODE INNER JOIN
                      dbo.Transactions_Inter_Rpt_Date2 AS Trans_Reporting_Date ON TRANS.TRA_REFNO = Trans_Reporting_Date.TRA_REFNO
WHERE     (TRANS.TRA_RAC_ACCNO <> ''0'') AND (TRANS.TRA_RAC_ACCNO <> ''1'') AND (dbo.Accounts.REN_Code IN (''REN_DAILY'', ''REN_WEEKLY'')) AND 
                      (Trans_Reporting_Date.Rep_Date BETWEEN Cal.Weekly_Start_Date AND Cal.Weekly_End_Date) OR
                      (TRANS.TRA_RAC_ACCNO <> ''0'') AND (TRANS.TRA_RAC_ACCNO <> ''1'') AND (dbo.Accounts.REN_Code IN (''REN_MONTHLY'', ''RENQUARTER0A'', 
                      ''RENQUARTER0B'')) AND (Trans_Reporting_Date.Rep_Date BETWEEN Cal.Monthly_Start_Date AND Cal.Monthly_End_Date);
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Inter1_Account_Ref] ON dbo.[Transactions_Inter1] ([Account_Ref]);
CREATE INDEX [Ix_Inter1_Year] ON dbo.[Transactions_Inter1] ([Year]);
CREATE INDEX [Ix_Inter1_Week] ON dbo.[Transactions_Inter1] ([Week]);
';

    -- 04 - Transactions from financial year 2007 onwards
    SET @Stage = N'04 - Transactions from financial year 2007 onwards';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter1_2007_Plus'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter1_2007_Plus];
';
    EXEC sys.sp_executesql N'
SELECT     dbo.Transactions_Inter1.TRA_REFNO, dbo.Transactions_Inter1.Account_Ref, dbo.Transactions_Inter1.REN_Code, dbo.Transactions_Inter1.Rep_Date, 
                      dbo.Transactions_Inter1.TRA_EFFECTIVE_DATE, dbo.Transactions_Inter1.Year, dbo.Transactions_Inter1.Week, 
                      dbo.Transactions_Inter1.TRA_TRT_CODE, dbo.Transactions_Inter1.TRA_TRS_CODE, dbo.Transactions_Inter1.TRA_PMY_CODE, 
                      dbo.Transactions_Inter1.Amount, dbo.Transactions_Inter1.Debit, dbo.Transactions_Inter1.Received, dbo.Transactions_Inter1.Write_Off, 
                      dbo.Transactions_Inter1.Rec_Former_Acc, dbo.Transactions_Inter1.Rec_Current_Acc, dbo.Transactions_Inter1.Rec_HB, 
                      dbo.Transactions_Inter1.Rec_SP, dbo.Transactions_Inter1.Rec_Acc_Holder, dbo.Transactions_Inter1.TRA_DATE, 
                      dbo.Transactions_Inter1.Debit_Standard, dbo.Transactions_Inter1.Debit_Adjustment, dbo.Transactions_Inter1.Mortgage_Cost, 
                      dbo.Transactions_Inter1.TRA_STR_REFNO, dbo.SUMMARY_TRANSACTIONS.STR_HEH_BATCH_REFNO
INTO dbo.[Transactions_Inter1_2007_Plus]
FROM         dbo.Transactions_Inter1 LEFT OUTER JOIN
                      dbo.SUMMARY_TRANSACTIONS ON dbo.Transactions_Inter1.TRA_STR_REFNO = dbo.SUMMARY_TRANSACTIONS.STR_REFNO
WHERE     (dbo.Transactions_Inter1.Year >= 2007);
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Inter1_2007_Plus_TRA_REFNO] ON dbo.[Transactions_Inter1_2007_Plus] ([TRA_REFNO]);
CREATE INDEX [Ix_Inter1_2007_Plus_Account_Ref] ON dbo.[Transactions_Inter1_2007_Plus] ([Account_Ref]);
CREATE INDEX [Ix_Inter1_2007_Plus_Year] ON dbo.[Transactions_Inter1_2007_Plus] ([Year]);
CREATE INDEX [Ix_Inter1_2007_Plus_Week] ON dbo.[Transactions_Inter1_2007_Plus] ([Week]);
';

    -- 05a - Weekly transaction totals
    SET @Stage = N'05a - Weekly transaction totals';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter2'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter2];
';
    EXEC sys.sp_executesql N'
SELECT     Account_Ref, Year, Week, SUM(Amount) AS Amount, SUM(Debit) AS Debit, SUM(Received) AS Received, SUM(Write_Off) AS Write_Off, 
                      SUM(Rec_Former_Acc) AS Rec_Former_Acc, SUM(Rec_Current_Acc) AS Rec_Current_Acc, SUM(Rec_HB) AS Rec_HB, SUM(Rec_SP) AS Rec_SP, 
                      SUM(Rec_Acc_Holder) AS Rec_Acc_Holder, SUM(Debit_Standard) AS Debit_Standard, SUM(Debit_Adjustment) AS Debit_Adjustment
INTO dbo.[Transactions_Inter2]
FROM         dbo.Transactions_Inter1 AS Trans
GROUP BY Account_Ref, Year, Week
HAVING      (SUM(Debit) <> 0) OR
                      (SUM(Received) <> 0) OR
                      (SUM(Write_Off) <> 0) OR
                      (SUM(Rec_Former_Acc) <> 0) OR
                      (SUM(Rec_Current_Acc) <> 0) OR
                      (SUM(Rec_HB) <> 0) OR
                      (SUM(Rec_SP) <> 0) OR
                      (SUM(Rec_Acc_Holder) <> 0) OR
                      (SUM(Debit_Standard) <> 0) OR
                      (SUM(Debit_Adjustment) <> 0);
';

    -- 05b - Monthly transaction totals
    SET @Stage = N'05b - Monthly transaction totals';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter2_Mth'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter2_Mth];
';
    EXEC sys.sp_executesql N'
SELECT     Account_Ref, Year(TRA_DATE) as ''Year'' , Month(TRA_DATE)as ''Month'' , SUM(Amount) AS Amount, SUM(Debit) AS Debit, SUM(Received) AS Received, SUM(Write_Off) AS Write_Off, 
                      SUM(Rec_Former_Acc) AS Rec_Former_Acc, SUM(Rec_Current_Acc) AS Rec_Current_Acc, SUM(Rec_HB) AS Rec_HB, SUM(Rec_SP) AS Rec_SP, 
                      SUM(Rec_Acc_Holder) AS Rec_Acc_Holder, SUM(Debit_Standard) AS Debit_Standard, SUM(Debit_Adjustment) AS Debit_Adjustment
INTO dbo.[Transactions_Inter2_Mth]
FROM         dbo.Transactions_Inter1 AS Trans
GROUP BY Account_Ref, Year(TRA_DATE), Month(TRA_DATE)
HAVING      (SUM(Debit) <> 0) OR
                      (SUM(Received) <> 0) OR
                      (SUM(Write_Off) <> 0) OR
                      (SUM(Rec_Former_Acc) <> 0) OR
                      (SUM(Rec_Current_Acc) <> 0) OR
                      (SUM(Rec_HB) <> 0) OR
                      (SUM(Rec_SP) <> 0) OR
                      (SUM(Rec_Acc_Holder) <> 0) OR
                      (SUM(Debit_Standard) <> 0) OR
                      (SUM(Debit_Adjustment) <> 0);
';

    -- 05c - Void summary dates
    SET @Stage = N'05c - Void summary dates';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Void_Trans_Summary_Date'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Void_Trans_Summary_Date];
';
    EXEC sys.sp_executesql N'
SELECT     dbo.VOID_DEBIT_DETAILS.VDE_VTR_REFNO, 
                      MAX(DATEADD(day, DATEDIFF(day, 0, dbo.SUMMARY_TRANSACTIONS.STR_BAL_PERIOD_DATE), 0)) AS Summary_Trans_Date
INTO dbo.[Void_Trans_Summary_Date]
FROM         dbo.SUMMARY_TRANSACTIONS INNER JOIN
                      dbo.VOID_DEBIT_DETAILS ON dbo.SUMMARY_TRANSACTIONS.STR_REFNO = dbo.VOID_DEBIT_DETAILS.VDE_STR_REFNO
WHERE     (dbo.SUMMARY_TRANSACTIONS.STR_BAL_PERIOD_DATE > ''20070401'') AND (dbo.SUMMARY_TRANSACTIONS.STR_TRT_CODE IN (''VDS'', ''VDA''))
GROUP BY dbo.VOID_DEBIT_DETAILS.VDE_VTR_REFNO;
';

    -- 05d - Debit details by charge element
    SET @Stage = N'05d - Debit details by charge element';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Inter_Debit1'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Inter_Debit1];
';
    EXEC sys.sp_executesql N'
;WITH vw_Charge_Element_Group AS (
    SELECT     EGM_ELE_CODE, 
                          CASE WHEN EGM_HRV_EGR_CODE = ''WATERCHG'' THEN ''SERVICECHG'' ELSE EGM_HRV_EGR_CODE END AS ''EGM_HRV_EGR_CODE''
    FROM         dbo.ELEMENT_GROUP_MEMBERS
    WHERE     (EGM_HRV_EGR_CODE IN (''OTHERCHARG'', ''RENTCHARGE'', ''SERVICECHG'', ''SUPPORTPCH'', ''CONTRACHG'', ''WATERCHG''))
)
SELECT     Trans.Account_Ref, Trans.Year, Trans.Week, vw_Charge_Element_Group.EGM_HRV_EGR_CODE AS Element_Grp, 
                      dbo.ELEMENTS.ELE_CODE, SUM(dbo.DEBIT_DETAILS.DDE_AMOUNT) AS Debit, SUM(CASE WHEN Trans.TRA_TRT_CODE IN (''DRS'', ''ADC'', ''REP'') 
                      THEN dbo.DEBIT_DETAILS.DDE_AMOUNT ELSE 0 END) AS Debit_Std, SUM(CASE WHEN Trans.TRA_TRT_CODE IN (''DRA'', ''DRP'', ''SCR'') 
                      THEN dbo.DEBIT_DETAILS.DDE_AMOUNT ELSE 0 END) AS Debit_Adj, SUM(CASE WHEN RER_REBATEABLE_IND = ''Y'' AND 
                      EGM_HRV_EGR_CODE = ''SERVICECHG'' AND Trans.TRA_TRT_CODE IN (''DRS'', ''ADC'', ''REP'') THEN dbo.DEBIT_DETAILS.DDE_AMOUNT ELSE 0 END) 
                      AS SERVICECHG_Eligible
INTO dbo.[Transactions_Inter_Debit1]
FROM         dbo.ELEMENTS INNER JOIN
                      dbo.DEBIT_DETAILS ON dbo.ELEMENTS.ELE_CODE = dbo.DEBIT_DETAILS.DDE_ELE_CODE INNER JOIN
                      vw_Charge_Element_Group ON dbo.ELEMENTS.ELE_CODE = vw_Charge_Element_Group.EGM_ELE_CODE INNER JOIN
                      dbo.Transactions_Inter1_2007_Plus AS Trans ON dbo.DEBIT_DETAILS.DDE_TRA_REFNO = Trans.TRA_REFNO LEFT OUTER JOIN
                          (SELECT     RER_ELE_CODE, RER_REBATEABLE_IND
                            FROM          dbo.RENT_ELEMRATES
                            WHERE      (MH_Datawarehouse.dbo.Test_Date(RER_START_DATE, RER_END_DATE, GETDATE()) = 1) AND (RER_REBATEABLE_IND = ''Y'')) AS Rebateable_Elements ON 
                      dbo.ELEMENTS.ELE_CODE = Rebateable_Elements.RER_ELE_CODE
WHERE     (Trans.Year >= 2007)
GROUP BY vw_Charge_Element_Group.EGM_HRV_EGR_CODE, dbo.ELEMENTS.ELE_CODE, Trans.Account_Ref, Trans.Year, Trans.Week;
';
    EXEC sys.sp_executesql N'
CREATE CLUSTERED COLUMNSTORE INDEX cci_Transactions_Inter_Debit1 ON dbo.Transactions_Inter_Debit1;
';

    -- 05e - Unmatched void accounts
    SET @Stage = N'05e - Unmatched void accounts';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Void_Trans_Account_Non_Match_Inter'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Void_Trans_Account_Non_Match_Inter];
';
    EXEC sys.sp_executesql N'
;WITH Void_Transactions_2007_Plus AS (
    SELECT     VTR_REFNO, VTR_PRO_REFNO, VTR_TRT_CODE, VTR_DR, VTR_EFFECTIVE_DATE, VTR_VOID_TRANSACTION_DATE, VTR_NOT_SUMMARIZED_IND, 
                          VTR_BRU_RUN_NO, VTR_VAT_DR, VTR_SAC_REFNO, VTR_TEXT--, Row_Inserted_Date
    FROM         dbo.VOID_TRANSACTIONS
    WHERE     (VTR_VOID_TRANSACTION_DATE >= CONVERT(DATETIME, ''2007-04-01 00:00:00'', 102))
),
Void_Trans_Prop_Effective_Date AS (
    SELECT     Void_Transactions_2007_Plus.VTR_PRO_REFNO, Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE, 
                          Time_Fin_Calendar.YearWeek AS Start_YearWeek
    FROM         Void_Transactions_2007_Plus CROSS JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar
    WHERE     (Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE BETWEEN Time_Fin_Calendar.Weekly_Start_Date AND 
                          Time_Fin_Calendar.Weekly_End_Date) OR
                          (Time_Fin_Calendar.YearWeek IS NULL)
    GROUP BY Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE, Void_Transactions_2007_Plus.VTR_PRO_REFNO, Time_Fin_Calendar.YearWeek
),
Void_Trans_Account_Match_Inter AS (
    SELECT     dbo.Accounts.Account_Ref, Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, dbo.Accounts.REN_Code
    FROM         dbo.Accounts INNER JOIN
                          Void_Trans_Prop_Effective_Date AS Void_Trans ON dbo.Accounts.Sys_PRO_REFNO = Void_Trans.VTR_PRO_REFNO AND 
                          dbo.Accounts.Account_Start_Date <= Void_Trans.VTR_EFFECTIVE_DATE AND 
                          (dbo.Accounts.Account_End_Date >= Void_Trans.VTR_EFFECTIVE_DATE OR
                          dbo.Accounts.Account_End_Date IS NULL)
    WHERE     (dbo.Accounts.Account_Type_Code = ''VOID'')
)
SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, Void_Trans.Start_YearWeek
INTO dbo.[Void_Trans_Account_Non_Match_Inter]
FROM         Void_Trans_Prop_Effective_Date AS Void_Trans LEFT OUTER JOIN
                      Void_Trans_Account_Match_Inter AS Void_Match ON Void_Trans.VTR_EFFECTIVE_DATE = Void_Match.VTR_EFFECTIVE_DATE AND 
                      Void_Trans.VTR_PRO_REFNO = Void_Match.VTR_PRO_REFNO
WHERE     (Void_Match.VTR_PRO_REFNO IS NULL)
GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, Void_Trans.Start_YearWeek;
';

    -- 05f - Resolve void accounts
    SET @Stage = N'05f - Resolve void accounts';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Void_Trans_Account'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Void_Trans_Account];
';
    EXEC sys.sp_executesql N'
;WITH Void_Transactions_2007_Plus AS (
    SELECT     VTR_REFNO, VTR_PRO_REFNO, VTR_TRT_CODE, VTR_DR, VTR_EFFECTIVE_DATE, VTR_VOID_TRANSACTION_DATE, VTR_NOT_SUMMARIZED_IND, 
                          VTR_BRU_RUN_NO, VTR_VAT_DR, VTR_SAC_REFNO, VTR_TEXT--, Row_Inserted_Date
    FROM         dbo.VOID_TRANSACTIONS
    WHERE     (VTR_VOID_TRANSACTION_DATE >= CONVERT(DATETIME, ''2007-04-01 00:00:00'', 102))
),
Void_Trans_Prop_Effective_Date AS (
    SELECT     Void_Transactions_2007_Plus.VTR_PRO_REFNO, Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE, 
                          Time_Fin_Calendar.YearWeek AS Start_YearWeek
    FROM         Void_Transactions_2007_Plus CROSS JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar
    WHERE     (Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE BETWEEN Time_Fin_Calendar.Weekly_Start_Date AND 
                          Time_Fin_Calendar.Weekly_End_Date) OR
                          (Time_Fin_Calendar.YearWeek IS NULL)
    GROUP BY Void_Transactions_2007_Plus.VTR_EFFECTIVE_DATE, Void_Transactions_2007_Plus.VTR_PRO_REFNO, Time_Fin_Calendar.YearWeek
),
Void_Trans_Account_Match_Inter AS (
    SELECT     dbo.Accounts.Account_Ref, Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, dbo.Accounts.REN_Code
    FROM         dbo.Accounts INNER JOIN
                          Void_Trans_Prop_Effective_Date AS Void_Trans ON dbo.Accounts.Sys_PRO_REFNO = Void_Trans.VTR_PRO_REFNO AND 
                          dbo.Accounts.Account_Start_Date <= Void_Trans.VTR_EFFECTIVE_DATE AND 
                          (dbo.Accounts.Account_End_Date >= Void_Trans.VTR_EFFECTIVE_DATE OR
                          dbo.Accounts.Account_End_Date IS NULL)
    WHERE     (dbo.Accounts.Account_Type_Code = ''VOID'')
),
Void_Trans_Account_Week_Match_Inter AS (
    SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
    FROM         dbo.Void_Trans_Account_Non_Match_Inter AS Void_Trans INNER JOIN
                              (SELECT     dbo.Accounts.Sys_PRO_REFNO, Time_Fin_Calendar.YearWeek AS Start_YearWeek, 
                                                       MAX(dbo.Accounts.Account_Ref) AS Account_Ref
                                FROM          dbo.Accounts CROSS JOIN
                                                       MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar
                                WHERE      (dbo.Accounts.REN_Code IN (''REN_WEEKLY'', ''REN_DAILY'')) AND (dbo.Accounts.Account_Type_Code = ''VOID'') AND 
                                                       (dbo.Accounts.Account_Start_Date BETWEEN Time_Fin_Calendar.Weekly_Start_Date AND 
                                                       Time_Fin_Calendar.Weekly_End_Date)
                                GROUP BY dbo.Accounts.Sys_PRO_REFNO, Time_Fin_Calendar.YearWeek) AS T1 ON 
                          Void_Trans.VTR_PRO_REFNO = T1.Sys_PRO_REFNO AND Void_Trans.Start_YearWeek = T1.Start_YearWeek
    GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
),
Void_Trans_Account_Month_Match_Inter AS (
    SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
    FROM         dbo.Void_Trans_Account_Non_Match_Inter AS Void_Trans INNER JOIN
                              (SELECT     Sys_PRO_REFNO, YEAR(Account_Start_Date) * 100 + MONTH(Account_Start_Date) AS Start_YearMonth, MAX(Account_Ref) 
                                                       AS Account_Ref
                                FROM          dbo.Accounts
                                WHERE      (REN_Code IN (''REN_MONTHLY'', ''RENQUARTER0A'', ''RENQUARTER0B'')) AND (Account_Type_Code = ''VOID'')
                                GROUP BY Sys_PRO_REFNO, YEAR(Account_Start_Date) * 100 + MONTH(Account_Start_Date)) AS T1 ON 
                          Void_Trans.VTR_PRO_REFNO = T1.Sys_PRO_REFNO AND YEAR(Void_Trans.VTR_EFFECTIVE_DATE) 
                          * 100 + MONTH(Void_Trans.VTR_EFFECTIVE_DATE) = T1.Start_YearMonth
    GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, T1.Account_Ref
),
Void_Trans_Account_Before_Match_Inter AS (
    SELECT     T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE, MAX(dbo.Accounts.Account_Ref) AS Account_Ref
    FROM         (SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, MAX(Acc1.Account_Start_Date) AS Nearest_Last_Date
                           FROM          dbo.Void_Trans_Account_Non_Match_Inter AS Void_Trans INNER JOIN
                                                  dbo.Accounts AS Acc1 ON Void_Trans.VTR_PRO_REFNO = Acc1.Sys_PRO_REFNO AND 
                                                  Void_Trans.VTR_EFFECTIVE_DATE > Acc1.Account_Start_Date
                           WHERE      (Acc1.Account_Type_Code = ''Void'')
                           GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE) AS T1 INNER JOIN
                          dbo.Accounts ON T1.VTR_PRO_REFNO = dbo.Accounts.Sys_PRO_REFNO AND T1.Nearest_Last_Date = dbo.Accounts.Account_Start_Date
    WHERE     (dbo.Accounts.Account_Type_Code = ''Void'')
    GROUP BY T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE
),
Void_Trans_Account_After_Match_Inter AS (
    SELECT     T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE, MAX(dbo.Accounts.Account_Ref) AS Account_Ref
    FROM         (SELECT     Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE, MIN(Acc1.Account_Start_Date) AS Nearest_Next_Date
                           FROM          dbo.Void_Trans_Account_Non_Match_Inter AS Void_Trans INNER JOIN
                                                  dbo.Accounts AS Acc1 ON Void_Trans.VTR_PRO_REFNO = Acc1.Sys_PRO_REFNO AND 
                                                  Void_Trans.VTR_EFFECTIVE_DATE < Acc1.Account_Start_Date
                           WHERE      (Acc1.Account_Type_Code = ''Void'')
                           GROUP BY Void_Trans.VTR_PRO_REFNO, Void_Trans.VTR_EFFECTIVE_DATE) AS T1 INNER JOIN
                          dbo.Accounts ON T1.VTR_PRO_REFNO = dbo.Accounts.Sys_PRO_REFNO AND T1.Nearest_Next_Date = dbo.Accounts.Account_Start_Date
    WHERE     (dbo.Accounts.Account_Type_Code = ''Void'')
    GROUP BY T1.VTR_PRO_REFNO, T1.VTR_EFFECTIVE_DATE
),
Void_Trans_Account_Near_Match_Inter AS (
    SELECT     Non_Match.VTR_PRO_REFNO, Non_Match.VTR_EFFECTIVE_DATE, Week_Match.Account_Ref AS Week_Acc_Ref, 
                          Month_Match.Account_Ref AS Month_Acc_Ref, Before_Match.Account_Ref AS Before_Acc_Ref, After_Match.Account_Ref AS After_Acc_Ref, 
                          ISNULL(Week_Match.Account_Ref, ISNULL(Month_Match.Account_Ref, ISNULL(Before_Match.Account_Ref, ISNULL(After_Match.Account_Ref, 
                          ''Void Unknown'')))) AS Account_Ref
    FROM         dbo.Void_Trans_Account_Non_Match_Inter AS Non_Match LEFT OUTER JOIN
                          Void_Trans_Account_After_Match_Inter AS After_Match ON Non_Match.VTR_PRO_REFNO = After_Match.VTR_PRO_REFNO AND 
                          Non_Match.VTR_EFFECTIVE_DATE = After_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                          Void_Trans_Account_Before_Match_Inter AS Before_Match ON Non_Match.VTR_PRO_REFNO = Before_Match.VTR_PRO_REFNO AND 
                          Non_Match.VTR_EFFECTIVE_DATE = Before_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                          Void_Trans_Account_Month_Match_Inter AS Month_Match ON Non_Match.VTR_PRO_REFNO = Month_Match.VTR_PRO_REFNO AND 
                          Non_Match.VTR_EFFECTIVE_DATE = Month_Match.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                          Void_Trans_Account_Week_Match_Inter AS Week_Match ON Non_Match.VTR_PRO_REFNO = Week_Match.VTR_PRO_REFNO AND 
                          Non_Match.VTR_EFFECTIVE_DATE = Week_Match.VTR_EFFECTIVE_DATE
)
SELECT     Trans_2007.VTR_REFNO, Trans_2007.VTR_PRO_REFNO, Trans_2007.VTR_TRT_CODE, 
                      Trans_2007.VTR_VOID_TRANSACTION_DATE, Trans_2007.VTR_EFFECTIVE_DATE, ISNULL(Void_Match.Account_Ref, ISNULL(Void_Near.Account_Ref, 
                      ''Void Unknown'')) AS Account_Ref, ISNULL(Void_Match.REN_Code, ISNULL(dbo.Accounts.REN_Code, ''REN_WEEKLY'')) AS Ren_Code, 
                      Trans_2007.VTR_DR AS Void_Loss
INTO dbo.[Void_Trans_Account]
FROM         dbo.Accounts INNER JOIN
                      Void_Trans_Account_Near_Match_Inter AS Void_Near ON dbo.Accounts.Account_Ref = Void_Near.Account_Ref RIGHT OUTER JOIN
                      Void_Transactions_2007_Plus AS Trans_2007 ON Void_Near.VTR_PRO_REFNO = Trans_2007.VTR_PRO_REFNO AND 
                      Void_Near.VTR_EFFECTIVE_DATE = Trans_2007.VTR_EFFECTIVE_DATE LEFT OUTER JOIN
                      Void_Trans_Account_Match_Inter AS Void_Match ON Trans_2007.VTR_PRO_REFNO = Void_Match.VTR_PRO_REFNO AND 
                      Trans_2007.VTR_EFFECTIVE_DATE = Void_Match.VTR_EFFECTIVE_DATE;
';

    -- 06a - Aggregate void debits
    SET @Stage = N'06a - Aggregate void debits';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Void_Debit2'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Void_Debit2];
';
    EXEC sys.sp_executesql N'
;WITH vw_Charge_Element_Group AS (
    SELECT     EGM_ELE_CODE, 
                          CASE WHEN EGM_HRV_EGR_CODE = ''WATERCHG'' THEN ''SERVICECHG'' ELSE EGM_HRV_EGR_CODE END AS ''EGM_HRV_EGR_CODE''
    FROM         dbo.ELEMENT_GROUP_MEMBERS
    WHERE     (EGM_HRV_EGR_CODE IN (''OTHERCHARG'', ''RENTCHARGE'', ''SERVICECHG'', ''SUPPORTPCH'', ''CONTRACHG'', ''WATERCHG''))
),
Void_Debit1 AS (
    SELECT     dbo.VOID_DEBIT_DETAILS.VDE_VTR_REFNO, SUM(CASE WHEN EGM_HRV_EGR_CODE = ''RENTCHARGE'' THEN VDE_AMOUNT ELSE 0 END) 
                          AS Void_RENTCHARGE, SUM(CASE WHEN EGM_HRV_EGR_CODE = ''SERVICECHG'' THEN VDE_AMOUNT ELSE 0 END) AS Void_SERVICECHG, 
                          SUM(CASE WHEN RER_REBATEABLE_IND = ''Y'' AND EGM_HRV_EGR_CODE = ''SERVICECHG'' THEN VDE_AMOUNT ELSE 0 END) 
                          AS Void_SERVICECHG_Eligible, SUM(CASE WHEN EGM_HRV_EGR_CODE = ''SUPPORTPCH'' THEN VDE_AMOUNT ELSE 0 END) AS Void_SUPPORTPCH,
                           SUM(CASE WHEN EGM_HRV_EGR_CODE = ''OTHERCHARG'' THEN VDE_AMOUNT ELSE 0 END) AS Void_OTHERCHARG, 
                          SUM(CASE WHEN EGM_HRV_EGR_CODE = ''CONTRACHG'' THEN VDE_AMOUNT ELSE 0 END) AS Void_CONTRACHG, 
                          SUM(CASE WHEN EGM_ELE_CODE = ''AFFORDABLE'' THEN VDE_AMOUNT ELSE 0 END) AS Void_AFFORDCHG
    FROM         dbo.VOID_DEBIT_DETAILS INNER JOIN
                          vw_Charge_Element_Group ON dbo.VOID_DEBIT_DETAILS.VDE_ELE_CODE = vw_Charge_Element_Group.EGM_ELE_CODE LEFT OUTER JOIN
                              (SELECT     RER_ELE_CODE, RER_REBATEABLE_IND
                                FROM          dbo.RENT_ELEMRATES
                                WHERE      (MH_Datawarehouse.dbo.Test_Date(RER_START_DATE, RER_END_DATE, GETDATE()) = 1) AND (RER_REBATEABLE_IND = ''Y'')) AS Rebateable_Elements ON 
                          dbo.VOID_DEBIT_DETAILS.VDE_ELE_CODE = Rebateable_Elements.RER_ELE_CODE
    GROUP BY dbo.VOID_DEBIT_DETAILS.VDE_VTR_REFNO
)
SELECT     dbo.Void_Trans_Account.VTR_REFNO, SUM(ISNULL(Void_Debit1.Void_RENTCHARGE, 0)) AS Void_RENTCHARGE, 
                      SUM(ISNULL(Void_Debit1.Void_SERVICECHG, 0)) AS Void_SERVICECHG, SUM(ISNULL(Void_Debit1.Void_SERVICECHG_Eligible, 0)) 
                      AS Void_SERVICECHG_Eligible, SUM(ISNULL(Void_Debit1.Void_SUPPORTPCH, 0)) AS Void_SUPPORTPCH, 
                      SUM(ISNULL(Void_Debit1.Void_OTHERCHARG, 0)) AS Void_OTHERCHARG, SUM(ISNULL(Void_Debit1.Void_CONTRACHG, 0)) 
                      AS Void_CONTRACHG, SUM(dbo.Void_Trans_Account.Void_Loss - ISNULL(Void_Debit1.Void_RENTCHARGE, 0) 
                      - ISNULL(Void_Debit1.Void_SERVICECHG, 0) - ISNULL(Void_Debit1.Void_SUPPORTPCH, 0) - ISNULL(Void_Debit1.Void_OTHERCHARG, 0) 
                      - ISNULL(Void_Debit1.Void_CONTRACHG, 0)) AS Void_Ungrouped, SUM(ISNULL(Void_Debit1.Void_AFFORDCHG, 0)) AS Void_AFFORDCHG
INTO dbo.[Void_Debit2]
FROM         dbo.Void_Trans_Account LEFT OUTER JOIN
                      Void_Debit1 ON dbo.Void_Trans_Account.VTR_REFNO = Void_Debit1.VDE_VTR_REFNO
GROUP BY dbo.Void_Trans_Account.VTR_REFNO;
';

    -- 06b - Clear combined transaction destination BEFORE both loads
    SET @Stage = N'06b - Clear combined transaction destination BEFORE both loads';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
TRUNCATE TABLE dbo.Transactions_Recent_Inter3;
';

    -- 06c - Load non-void transactions (original explicit column mapping)
    SET @Stage = N'06c - Load non-void transactions (original explicit column mapping)';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
;WITH Transactions_Inter_Debit2 AS (
    SELECT     Account_Ref, Year, Week, SUM(Debit) AS Debit, SUM(Debit_Std) AS Debit_Std, SUM(Debit_Adj) AS Debit_Adj, 
                          SUM(CASE WHEN Element_Grp = ''RENTCHARGE'' THEN Debit ELSE 0 END) AS RENTCHARGE, 
                          SUM(CASE WHEN Element_Grp = ''SERVICECHG'' THEN Debit ELSE 0 END) AS SERVICECHG, SUM(SERVICECHG_Eligible) AS SERVICECHG_Eligible, 
                          SUM(CASE WHEN Element_Grp = ''SUPPORTPCH'' THEN Debit ELSE 0 END) AS SUPPORTPCH, 
                          SUM(CASE WHEN Element_Grp = ''OTHERCHARG'' THEN Debit ELSE 0 END) AS OTHERCHARG, 
                          SUM(CASE WHEN Element_Grp = ''CONTRACHG'' THEN Debit ELSE 0 END) AS CONTRACHG, 
                          SUM(CASE WHEN ELE_CODE = ''AFFORDABLE'' THEN Debit ELSE 0 END) AS AFFORDCHG, 
                          SUM(CASE WHEN Element_Grp = ''RENTCHARGE'' THEN Debit_Std ELSE 0 END) AS RENTCHARGE_Std, 
                          SUM(CASE WHEN Element_Grp = ''SERVICECHG'' THEN Debit_Std ELSE 0 END) AS SERVICECHG_Std, 
                          SUM(CASE WHEN Element_Grp = ''SUPPORTPCH'' THEN Debit_Std ELSE 0 END) AS SUPPORTPCH_Std, 
                          SUM(CASE WHEN Element_Grp = ''OTHERCHARG'' THEN Debit_Std ELSE 0 END) AS OTHERCHARG_Std, 
                          SUM(CASE WHEN Element_Grp = ''CONTRACHG'' THEN Debit_Std ELSE 0 END) AS CONTRACHG_Std, 
                          SUM(CASE WHEN ELE_CODE = ''AFFORDABLE'' THEN Debit_Std ELSE 0 END) AS AFFORDCHG_Std, 
                          SUM(CASE WHEN Element_Grp = ''RENTCHARGE'' THEN Debit_Adj ELSE 0 END) AS RENTCHARGE_Adj, 
                          SUM(CASE WHEN Element_Grp = ''SERVICECHG'' THEN Debit_Adj ELSE 0 END) AS SERVICECHG_Adj, 
                          SUM(CASE WHEN Element_Grp = ''SUPPORTPCH'' THEN Debit_Adj ELSE 0 END) AS SUPPORTPCH_Adj, 
                          SUM(CASE WHEN Element_Grp = ''OTHERCHARG'' THEN Debit_Adj ELSE 0 END) AS OTHERCHARG_Adj, 
                          SUM(CASE WHEN Element_Grp = ''CONTRACHG'' THEN Debit_Adj ELSE 0 END) AS CONTRACHG_Adj, 
                          SUM(CASE WHEN ELE_CODE = ''AFFORDABLE'' THEN Debit_Adj ELSE 0 END) AS AFFORDCHG_Adj
    FROM         dbo.Transactions_Inter_Debit1
    GROUP BY Year, Week, Account_Ref
),
Transactions_Recent_Inter1 AS (
SELECT     Trans.Account_Ref, Trans.Year, Trans.Week, Trans.Amount, Trans.Debit, Trans.Received, Trans.Write_Off, 
                      ISNULL(Debits.RENTCHARGE, 0) AS RENTCHARGE, ISNULL(Debits.SERVICECHG, 0) AS SERVICECHG, ISNULL(Debits.SERVICECHG_Eligible, 0) 
                      AS SERVICECHG_Eligible, ISNULL(Debits.SUPPORTPCH, 0) AS SUPPORTPCH, ISNULL(Debits.OTHERCHARG, 0) AS OTHERCHARG, 
                      ISNULL(Debits.CONTRACHG, 0) AS CONTRACHG, ISNULL(Debits.AFFORDCHG, 0) AS AFFORDCHG, ISNULL(Trans.Debit, 0) - ISNULL(Debits.Debit, 0) 
                      AS Debit_Ungrouped, Trans.Rec_Former_Acc, Trans.Rec_Current_Acc, Trans.Rec_HB, Trans.Rec_SP, Trans.Rec_Acc_Holder, Trans.Debit_Standard, 
                      Trans.Debit_Adjustment, ISNULL(Debits.RENTCHARGE_Std, 0) AS RENTCHARGE_Std, ISNULL(Debits.SERVICECHG_Std, 0) AS SERVICECHG_Std, 
                      ISNULL(Debits.SUPPORTPCH_Std, 0) AS SUPPORTPCH_Std, ISNULL(Debits.OTHERCHARG_Std, 0) AS OTHERCHARG_Std, 
                      ISNULL(Debits.CONTRACHG_Std, 0) AS CONTRACHG_Std, ISNULL(Debits.AFFORDCHG_Std, 0) AS AFFORDCHG_Std, ISNULL(Trans.Debit_Standard, 0) 
                      - ISNULL(Debits.Debit_Std, 0) AS Debit_Ungrouped_Std, ISNULL(Debits.RENTCHARGE_Adj, 0) AS RENTCHARGE_Adj, ISNULL(Debits.SERVICECHG_Adj, 
                      0) AS SERVICECHG_Adj, ISNULL(Debits.SUPPORTPCH_Adj, 0) AS SUPPORTPCH_Adj, ISNULL(Debits.OTHERCHARG_Adj, 0) AS OTHERCHARG_Adj, 
                      ISNULL(Debits.CONTRACHG_Adj, 0) AS CONTRACHG_Adj, ISNULL(Debits.AFFORDCHG_Adj, 0) AS AFFORDCHG_Adj, ISNULL(Trans.Debit_Adjustment, 0) 
                      - ISNULL(Debits.Debit_Adj, 0) AS Debit_Ungrouped_Adj
FROM         dbo.Transactions_Inter2 AS Trans LEFT OUTER JOIN
                      Transactions_Inter_Debit2 AS Debits ON Trans.Account_Ref = Debits.Account_Ref AND Trans.Year = Debits.Year AND 
                      Trans.Week = Debits.Week
WHERE     (Trans.Year >= 2007)
)
INSERT INTO MH_Staging.dbo.Transactions_Recent_Inter3
	(Account_Ref, Year, Week, Amount, Debit, Received, Write_Off, RENTCHARGE, SERVICECHG, SERVICECHG_Eligible, SUPPORTPCH, OTHERCHARG, Debit_Ungrouped, Rec_Former_Acc, Rec_Current_Acc, Rec_HB, Rec_SP, Gross_Debit_Standard, Debit_Adjustment, RENTCHARGE_Std, SERVICECHG_Std, OTHERCHARG_Std, Debit_Ungrouped_Std, RENTCHARGE_Adj, SERVICECHG_Adj, SUPPORTPCH_Adj, OTHERCHARG_Adj, Debit_Ungrouped_Adj, CONTRACHG, CONTRACHG_Std, CONTRACHG_Adj, AFFORDCHG, AFFORDCHG_Std, AFFORDCHG_Adj)
SELECT Account_Ref, Year, Week, Amount, Debit, Received, Write_Off, RENTCHARGE, SERVICECHG, SERVICECHG_Eligible, SUPPORTPCH, OTHERCHARG, Debit_Ungrouped, Rec_Former_Acc, Rec_Current_Acc, Rec_HB, Rec_SP, Debit_Standard, Debit_Adjustment, RENTCHARGE_Std, SERVICECHG_Std, OTHERCHARG_Std, Debit_Ungrouped_Std, RENTCHARGE_Adj, SERVICECHG_Adj, SUPPORTPCH_Adj, OTHERCHARG_Adj, Debit_Ungrouped_Adj, CONTRACHG, CONTRACHG_Std, CONTRACHG_Adj, AFFORDCHG, AFFORDCHG_Std, AFFORDCHG_Adj
FROM Transactions_Recent_Inter1;
';

    -- 06d - Load void transactions (verify proposed name mapping)
    SET @Stage = N'06d - Load void transactions (verify proposed name mapping)';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
;WITH Admin_Periods_Bal AS (
    SELECT     dbo.ADMIN_PERIODS.*
    FROM         dbo.ADMIN_PERIODS
    WHERE     (APE_ADMIN_PERIOD_TYPE = ''BAL'')
),
Transactions_Inter_Void AS (
    SELECT     dbo.Void_Trans_Account.Account_Ref, Admin_Periods.APE_AYE_YEAR AS Year, Admin_Periods.APE_PERIOD_NO AS Week, 
                          SUM(dbo.Void_Trans_Account.Void_Loss) AS Void_Loss, SUM(CASE WHEN Void_Available = ''Y'' THEN Void_Loss ELSE 0 END) 
                          AS Void_Loss_Available, SUM(CASE WHEN Void_Available = ''N'' OR
                          Void_Available IS NULL THEN Void_Loss ELSE 0 END) AS Void_Loss_Unavailable, SUM(CASE WHEN VTR_TRT_CODE IN (''VDS'', ''VDL'') 
                          THEN Void_Loss ELSE 0 END) AS Void_Loss_Std, SUM(CASE WHEN VTR_TRT_CODE IN (''VDA'') THEN Void_Loss ELSE 0 END) AS Void_Loss_Adj, 
                          SUM(dbo.Void_Debit2.Void_RENTCHARGE) AS Void_RENTCHARGE, SUM(dbo.Void_Debit2.Void_SERVICECHG) AS Void_SERVICECHG, 
                          SUM(dbo.Void_Debit2.Void_SERVICECHG_Eligible) AS Void_SERVICECHG_Eligible, SUM(dbo.Void_Debit2.Void_SUPPORTPCH) AS Void_SUPPORTPCH, 
                          SUM(dbo.Void_Debit2.Void_CONTRACHG) AS Void_CONTRACHG, SUM(dbo.Void_Debit2.Void_OTHERCHARG) AS Void_OTHERCHARG, 
                          SUM(dbo.Void_Debit2.Void_AFFORDCHG) AS Void_AFFORDCHG, SUM(dbo.Void_Debit2.Void_Ungrouped) AS Void_Ungrouped, 
                          SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_RENTCHARGE ELSE 0 END) AS Available_RENTCHARGE_Std,
                           SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_SERVICECHG ELSE 0 END) AS Available_SERVICECHG_Std, 
                          SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_SUPPORTPCH ELSE 0 END) AS Available_SUPPORTPCH_Std,
                           SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_OTHERCHARG ELSE 0 END) 
                          AS Available_OTHERCHARG_Std, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_CONTRACHG ELSE 0 END) 
                          AS Available_CONTRACHG_Std, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_AFFORDCHG ELSE 0 END) 
                          AS Available_AFFORDCHG_Std, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_Ungrouped ELSE 0 END) 
                          AS Available_Ungrouped_Std, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_RENTCHARGE ELSE 0 END) 
                          AS Available_RENTCHARGE_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_SERVICECHG ELSE 0 END) 
                          AS Available_SERVICECHG_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_SUPPORTPCH ELSE 0 END) 
                          AS Available_SUPPORTPCH_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_OTHERCHARG ELSE 0 END) 
                          AS Available_OTHERCHARG_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_CONTRACHG ELSE 0 END) 
                          AS Available_CONTRACHG_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_AFFORDCHG ELSE 0 END) 
                          AS Available_AFFORDCHG_Adj, SUM(CASE WHEN Void_Available = ''Y'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_Ungrouped ELSE 0 END) 
                          AS Available_Ungrouped_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_RENTCHARGE ELSE 0 END) 
                          AS Unavailable_RENTCHARGE_Std, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') 
                          THEN Void_SERVICECHG ELSE 0 END) AS Unavailable_SERVICECHG_Std, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', 
                          ''VDL'') THEN Void_SUPPORTPCH ELSE 0 END) AS Unavailable_SUPPORTPCH_Std, SUM(CASE WHEN Void_Available = ''N'' AND 
                          VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_OTHERCHARG ELSE 0 END) AS Unavailable_OTHERCHARG_Std, 
                          SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_CONTRACHG ELSE 0 END) AS Unavailable_CONTRACHG_Std,
                           SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_AFFORDCHG ELSE 0 END) 
                          AS Unavailable_AFFORDCHG_Std, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDS'', ''VDL'') THEN Void_Ungrouped ELSE 0 END) 
                          AS Unavailable_Ungrouped_Std, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_RENTCHARGE ELSE 0 END) 
                          AS Unavailable_RENTCHARGE_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_SERVICECHG ELSE 0 END) 
                          AS Unavailable_SERVICECHG_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_SUPPORTPCH ELSE 0 END) 
                          AS Unavailable_SUPPORTPCH_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_OTHERCHARG ELSE 0 END) 
                          AS Unavailable_OTHERCHARG_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_CONTRACHG ELSE 0 END) 
                          AS Unavailable_CONTRACHG_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_AFFORDCHG ELSE 0 END) 
                          AS Unavailable_AFFORDCHG_Adj, SUM(CASE WHEN Void_Available = ''N'' AND VTR_TRT_CODE IN (''VDA'') THEN Void_Ungrouped ELSE 0 END) 
                          AS Unavailable_Ungrouped_Adj
    FROM         dbo.Void_Trans_Account INNER JOIN
                          dbo.Void_Trans_Summary_Date ON dbo.Void_Trans_Account.VTR_REFNO = dbo.Void_Trans_Summary_Date.VDE_VTR_REFNO INNER JOIN
                          Admin_Periods_Bal AS Admin_Periods ON dbo.Void_Trans_Account.Ren_Code = Admin_Periods.APE_AYE_AUN_CODE LEFT OUTER JOIN
                          dbo.Void_Debit2 ON dbo.Void_Trans_Account.VTR_REFNO = dbo.Void_Debit2.VTR_REFNO LEFT OUTER JOIN
                          dbo.Accounts ON dbo.Void_Trans_Account.Account_Ref = dbo.Accounts.Account_Ref
    WHERE     (Admin_Periods.APE_AYE_YEAR >= 2007) AND (dbo.Void_Trans_Summary_Date.Summary_Trans_Date BETWEEN 
                          Admin_Periods.APE_START_DATE AND Admin_Periods.APE_END_DATE)
    GROUP BY dbo.Void_Trans_Account.Account_Ref, Admin_Periods.APE_AYE_YEAR, Admin_Periods.APE_PERIOD_NO
)
INSERT INTO dbo.[Transactions_Recent_Inter3] (
    [Account_Ref], [Year], [Week], [Amount], [Void_Loss], [Void_Loss_Available],
    [Void_Loss_Unavailable], [Void_Loss_Std], [Void_Loss_Adj], [Void_RENTCHARGE], [Void_SERVICECHG], [Void_SERVICECHG_Eligible],
    [Void_SUPPORTPCH], [Void_OTHERCHARG], [Void_CONTRACHG], [Void_AFFORDCHG], [Void_Ungrouped], [Available_RENTCHARGE_Std],
    [Available_SERVICECHG_Std], [Available_SUPPORTPCH_Std], [Available_OTHERCHARG_Std], [Available_CONTRACHG_Std], [Available_AFFORDCHG_Std], [Available_Ungrouped_Std],
    [Available_RENTCHARGE_Adj], [Available_SERVICECHG_Adj], [Available_SUPPORTPCH_Adj], [Available_OTHERCHARG_Adj], [Available_CONTRACHG_Adj], [Available_AFFORDCHG_Adj],
    [Available_Ungrouped_Adj], [Unavailable_RENTCHARGE_Std], [Unavailable_SERVICECHG_Std], [Unavailable_SUPPORTPCH_Std], [Unavailable_OTHERCHARG_Std], [Unavailable_CONTRACHG_Std],
    [Unavailable_AFFORDCHG_Std], [Unavailable_Ungrouped_Std], [Unavailable_RENTCHARGE_Adj], [Unavailable_SERVICECHG_Adj], [Unavailable_SUPPORTPCH_Adj], [Unavailable_OTHERCHARG_Adj],
    [Unavailable_CONTRACHG_Adj], [Unavailable_AFFORDCHG_Adj], [Unavailable_Ungrouped_Adj]
)
SELECT     Account_Ref, Year, Week, - ISNULL(Void_Loss, 0) AS Amount, ISNULL(Void_Loss, 0) AS Void_Loss, ISNULL(Void_Loss_Available, 
                      0) AS Void_Loss_Available, ISNULL(Void_Loss_Unavailable, 0) AS Void_Loss_Unavailable, ISNULL(Void_Loss_Std, 0) AS Void_Loss_Std, 
                      ISNULL(Void_Loss_Adj, 0) AS Void_Loss_Adj, ISNULL(Void_RENTCHARGE, 0) AS Void_RENTCHARGE, ISNULL(Void_SERVICECHG, 0) 
                      AS Void_SERVICECHG, ISNULL(Void_SERVICECHG_Eligible, 0) AS Void_SERVICECHG_Eligible, ISNULL(Void_SUPPORTPCH, 0) AS Void_SUPPORTPCH, 
                      ISNULL(Void_OTHERCHARG, 0) AS Void_OTHERCHARG, ISNULL(Void_CONTRACHG, 0) AS Void_CONTRACHG, ISNULL(Void_AFFORDCHG, 0) 
                      AS Void_AFFORDCHG, ISNULL(Void_Ungrouped, 0) AS Void_Ungrouped, ISNULL(Available_RENTCHARGE_Std, 0) AS Available_RENTCHARGE_Std, 
                      ISNULL(Available_SERVICECHG_Std, 0) AS Available_SERVICECHG_Std, ISNULL(Available_SUPPORTPCH_Std, 0) AS Available_SUPPORTPCH_Std, 
                      ISNULL(Available_OTHERCHARG_Std, 0) AS Available_OTHERCHARG_Std, ISNULL(Available_CONTRACHG_Std, 0) AS Available_CONTRACHG_Std, 
                      ISNULL(Available_AFFORDCHG_Std, 0) AS Available_AFFORDCHG_Std, ISNULL(Available_Ungrouped_Std, 0) AS Available_Ungrouped_Std, 
                      ISNULL(Available_RENTCHARGE_Adj, 0) AS Available_RENTCHARGE_Adj, ISNULL(Available_SERVICECHG_Adj, 0) AS Available_SERVICECHG_Adj, 
                      ISNULL(Available_SUPPORTPCH_Adj, 0) AS Available_SUPPORTPCH_Adj, ISNULL(Available_OTHERCHARG_Adj, 0) AS Available_OTHERCHARG_Adj, 
                      ISNULL(Available_CONTRACHG_Adj, 0) AS Available_CONTRACHG_Adj, ISNULL(Available_AFFORDCHG_Adj, 0) AS Available_AFFORDCHG_Adj, 
                      ISNULL(Available_Ungrouped_Adj, 0) AS Available_Ungrouped_Adj, ISNULL(Unavailable_RENTCHARGE_Std, 0) AS Unavailable_RENTCHARGE_Std, 
                      ISNULL(Unavailable_SERVICECHG_Std, 0) AS Unavailable_SERVICECHG_Std, ISNULL(Unavailable_SUPPORTPCH_Std, 0) 
                      AS Unavailable_SUPPORTPCH_Std, ISNULL(Unavailable_OTHERCHARG_Std, 0) AS Unavailable_OTHERCHARG_Std, 
                      ISNULL(Unavailable_CONTRACHG_Std, 0) AS Unavailable_CONTRACHG_Std, ISNULL(Unavailable_AFFORDCHG_Std, 0) 
                      AS Unavailable_AFFORDCHG_Std, ISNULL(Unavailable_Ungrouped_Std, 0) AS Unavailable_Ungrouped_Std, ISNULL(Unavailable_RENTCHARGE_Adj, 
                      0) AS Unavailable_RENTCHARGE_Adj, ISNULL(Unavailable_SERVICECHG_Adj, 0) AS Unavailable_SERVICECHG_Adj, 
                      ISNULL(Unavailable_SUPPORTPCH_Adj, 0) AS Unavailable_SUPPORTPCH_Adj, ISNULL(Unavailable_OTHERCHARG_Adj, 0) 
                      AS Unavailable_OTHERCHARG_Adj, ISNULL(Unavailable_CONTRACHG_Adj, 0) AS Unavailable_CONTRACHG_Adj, 
                      ISNULL(Unavailable_AFFORDCHG_Adj, 0) AS Unavailable_AFFORDCHG_Adj, ISNULL(Unavailable_Ungrouped_Adj, 0) 
                      AS Unavailable_Ungrouped_Adj
FROM         Transactions_Inter_Void AS Voids
WHERE     (Year >= 2007);
';

    -- 07a - Calculate previous year closing balances
    SET @Stage = N'07a - Calculate previous year closing balances';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Inter_Bal_LYE'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Inter_Bal_LYE];
';
    EXEC sys.sp_executesql N'
;WITH Time_Fin_Calendar_Latest_Week_All_Years AS (
    SELECT Year, Week, Year - 1 AS Last_Year, Weekly_Start_Date, Weekly_End_Date, Monthly_Start_Date, Monthly_End_Date
    FROM MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal
    WHERE (Year_Last_Week = ''Y'')
)
SELECT     Trans.Account_Ref, SUM(Trans.Debit) AS Debit_LYE, SUM(Trans.Received) AS Received_LYE, SUM(Trans.Write_Off) AS Write_Off_LYE, 
                      SUM(Trans.Debit) - SUM(Trans.Received) - SUM(Trans.Write_Off) AS Balance_LYE, 
                      Time_Fin_Calendar_Latest_Week_All_Years.Year AS Last_Year
INTO dbo.[Transactions_Recent_Inter_Bal_LYE]
FROM         dbo.Transactions_Inter2 AS Trans INNER JOIN
                      Time_Fin_Calendar_Latest_Week_All_Years ON Trans.Year <= Time_Fin_Calendar_Latest_Week_All_Years.Last_Year
WHERE     (Trans.Account_Ref <> ''0'') AND (Trans.Account_Ref <> ''1'')
GROUP BY Trans.Account_Ref, Time_Fin_Calendar_Latest_Week_All_Years.Year;
';

    -- 07b - Calculate current-year cumulative transaction totals
    SET @Stage = N'07b - Calculate current-year cumulative transaction totals';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Inter_YTD_Current_Year'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Inter_YTD_Current_Year];
';
    EXEC sys.sp_executesql N'
;WITH Time_Fin_Cal_YTD_Calc AS (
    SELECT Cal.Year, Cal.Week, Cal_ToInc.Week AS Week_Include, Cal.YTD_Inc
    FROM MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal_ToInc INNER JOIN
         MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal ON Cal_ToInc.Year = Cal.Year AND Cal_ToInc.Week <= Cal.Week
    WHERE (Cal.YTD_Inc = ''Y'') AND (Cal_ToInc.Year >= 2007)
)
SELECT     Trans.Account_Ref, Trans.Year, Time_Fin_Cal_YTD_Calc.Week, SUM(Trans.Amount) AS Amount_YTD, SUM(Trans.Debit) 
                      AS Debit_YTD, SUM(Trans.Received) AS Received_YTD, SUM(Trans.Write_Off) AS Write_Off_YTD, SUM(Trans.Void_Loss) AS Void_Loss_YTD, 
                      SUM(Trans.RENTCHARGE) AS RENTCHARGE_YTD, SUM(Trans.SERVICECHG) AS SERVICECHG_YTD, SUM(Trans.SUPPORTPCH) 
                      AS SUPPORTPCH_YTD, SUM(Trans.OTHERCHARG) AS OTHERCHARG_YTD, SUM(Trans.CONTRACHG) AS CONTRACHG_YTD, SUM(Trans.AFFORDCHG) 
                      AS AFFORDCHG_YTD, SUM(Trans.Debit_Ungrouped) AS Debit_Ungrouped_YTD, SUM(Trans.Rec_Former_Acc) AS Rec_Former_Acc_YTD, 
                      SUM(Trans.Rec_Current_Acc) AS Rec_Current_Acc_YTD, SUM(Trans.Rec_HB) AS Rec_HB_YTD, SUM(Trans.Rec_SP) AS Rec_SP_YTD, 
                      SUM(Trans.Rec_Acc_Holder) AS Rec_Acc_Holder_YTD, SUM(Trans.Void_Loss_Available) AS Void_Loss_Available_YTD, 
                      SUM(Trans.Void_Loss_Unavailable) AS Void_Loss_Unavailable_YTD
INTO dbo.[Transactions_Recent_Inter_YTD_Current_Year]
FROM         dbo.Transactions_Recent_Inter3 AS Trans INNER JOIN
                      Time_Fin_Cal_YTD_Calc ON Trans.Year = Time_Fin_Cal_YTD_Calc.Year AND 
                      Trans.Week = Time_Fin_Cal_YTD_Calc.Week_Include INNER JOIN
                      dbo.Current_Year ON Trans.Year = dbo.Current_Year.year
GROUP BY Trans.Account_Ref, Trans.Year, Time_Fin_Cal_YTD_Calc.Week;
';

    -- 07c - Combine weekly and cumulative current-year totals
    SET @Stage = N'07c - Combine weekly and cumulative current-year totals';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Inter4_Current_Year'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Inter4_Current_Year];
';
    EXEC sys.sp_executesql N'
;WITH Transactions_Recent_Inter_Bal_LYE_Week AS (
    SELECT     dbo.Transactions_Recent_Inter_Bal_LYE.Account_Ref, Cal.Year, Cal.Week, dbo.Transactions_Recent_Inter_Bal_LYE.Debit_LYE, 
                          dbo.Transactions_Recent_Inter_Bal_LYE.Write_Off_LYE, dbo.Transactions_Recent_Inter_Bal_LYE.Balance_LYE, 
                          dbo.Transactions_Recent_Inter_Bal_LYE.Received_LYE
    FROM         dbo.Transactions_Recent_Inter_Bal_LYE INNER JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal ON dbo.Transactions_Recent_Inter_Bal_LYE.Last_Year = Cal.Year
    WHERE     (Cal.YTD_Inc = ''Y'') AND (dbo.Transactions_Recent_Inter_Bal_LYE.Balance_LYE <> 0) AND (Cal.Year >= 2007)
)
SELECT     ISNULL(Trans_YTD.Account_Ref, Tran_Bal.Account_Ref) AS Account_Ref, ISNULL(Trans_YTD.Year, Tran_Bal.Year) AS Year, 
                      ISNULL(Trans_YTD.Week, Tran_Bal.Week) AS Week, Trans3.Amount, ISNULL(Tran_Bal.Balance_LYE, 0) + ISNULL(Trans_YTD.Debit_YTD, 0) 
                      - ISNULL(Trans_YTD.Received_YTD, 0) - ISNULL(Trans_YTD.Write_Off_YTD, 0) AS Balance, Trans3.Debit, Trans3.Received, Trans3.Write_Off, 
                      Trans3.Void_Loss, ISNULL(Trans3.Debit, 0) + ISNULL(Trans3.Void_Loss, 0) AS Gross_Debit, Trans3.RENTCHARGE, Trans3.SERVICECHG, 
                      Trans3.SERVICECHG_Eligible, Trans3.SUPPORTPCH, Trans3.OTHERCHARG, Trans3.CONTRACHG, Trans3.AFFORDCHG, Trans3.Debit_Ungrouped, 
                      Trans3.Rec_Former_Acc, Trans3.Rec_Current_Acc, Trans3.Rec_HB, Trans3.Rec_SP, Trans3.Rec_Acc_Holder, Trans3.Void_Loss_Available, 
                      Trans3.Void_Loss_Unavailable, Trans3.Gross_Debit_Standard, Trans3.Debit_Adjustment, Trans3.RENTCHARGE_Std, Trans3.SERVICECHG_Std, 
                      Trans3.SUPPORTPCH_Std, Trans3.OTHERCHARG_Std, Trans3.CONTRACHG_Std, Trans3.AFFORDCHG_Std, Trans3.Debit_Ungrouped_Std, 
                      Trans3.RENTCHARGE_Adj, Trans3.SERVICECHG_Adj, Trans3.SUPPORTPCH_Adj, Trans3.OTHERCHARG_Adj, Trans3.CONTRACHG_Adj, 
                      Trans3.AFFORDCHG_Adj, Trans3.Debit_Ungrouped_Adj, Trans3.Void_RENTCHARGE, Trans3.Void_SERVICECHG, Trans3.Void_SERVICECHG_Eligible, 
                      Trans3.Void_SUPPORTPCH, Trans3.Void_OTHERCHARG, Trans3.Void_CONTRACHG, Trans3.Void_AFFORDCHG, Trans3.Void_Ungrouped, 
                      Trans3.Available_RENTCHARGE_Std, Trans3.Available_SERVICECHG_Std, Trans3.Available_SUPPORTPCH_Std, Trans3.Available_OTHERCHARG_Std, 
                      Trans3.Available_CONTRACHG_Std, Trans3.Available_AFFORDCHG_Std, Trans3.Available_Ungrouped_Std, Trans3.Available_RENTCHARGE_Adj, 
                      Trans3.Available_SERVICECHG_Adj, Trans3.Available_SUPPORTPCH_Adj, Trans3.Available_OTHERCHARG_Adj, Trans3.Available_CONTRACHG_Adj, 
                      Trans3.Available_AFFORDCHG_Adj, Trans3.Available_Ungrouped_Adj, Trans3.Unavailable_RENTCHARGE_Std, Trans3.Unavailable_SERVICECHG_Std, 
                      Trans3.Unavailable_SUPPORTPCH_Std, Trans3.Unavailable_OTHERCHARG_Std, Trans3.Unavailable_CONTRACHG_Std, 
                      Trans3.Unavailable_AFFORDCHG_Std, Trans3.Unavailable_Ungrouped_Std, Trans3.Unavailable_RENTCHARGE_Adj, 
                      Trans3.Unavailable_SERVICECHG_Adj, Trans3.Unavailable_SUPPORTPCH_Adj, Trans3.Unavailable_OTHERCHARG_Adj, 
                      Trans3.UNavailable_CONTRACHG_Adj, Trans3.Unavailable_AFFORDCHG_Adj, Trans3.Unavailable_Ungrouped_Adj, Trans_YTD.Amount_YTD, 
                      Trans_YTD.Debit_YTD, Trans_YTD.Received_YTD, Trans_YTD.Write_Off_YTD, Trans_YTD.Void_Loss_YTD, ISNULL(Trans_YTD.Debit_YTD, 0) 
                      + ISNULL(Trans_YTD.Void_Loss_YTD, 0) AS Gross_Debit_YTD, Trans_YTD.RENTCHARGE_YTD, Trans_YTD.SERVICECHG_YTD, 
                      Trans_YTD.SUPPORTPCH_YTD, Trans_YTD.OTHERCHARG_YTD, Trans_YTD.CONTRACHG_YTD, Trans_YTD.AFFORDCHG_YTD, 
                      Trans_YTD.Debit_Ungrouped_YTD, Trans_YTD.Rec_Former_Acc_YTD, Trans_YTD.Rec_Current_Acc_YTD, Trans_YTD.Rec_HB_YTD, 
                      Trans_YTD.Rec_SP_YTD, Trans_YTD.Rec_Acc_Holder_YTD, Trans_YTD.Void_Loss_Available_YTD, Trans_YTD.Void_Loss_Unavailable_YTD, 
                      Tran_Bal.Debit_LYE, Tran_Bal.Received_LYE, Tran_Bal.Write_Off_LYE, Tran_Bal.Balance_LYE
INTO dbo.[Transactions_Recent_Inter4_Current_Year]
FROM         Transactions_Recent_Inter_Bal_LYE_Week AS Tran_Bal FULL OUTER JOIN
                      dbo.Transactions_Recent_Inter3 AS Trans3 RIGHT OUTER JOIN    
                      dbo.Transactions_Recent_Inter_YTD_Current_Year AS Trans_YTD ON Trans3.Account_Ref = Trans_YTD.Account_Ref AND 
                      Trans3.Year = Trans_YTD.Year AND Trans3.Week = Trans_YTD.Week ON Tran_Bal.Account_Ref = Trans_YTD.Account_Ref AND 
                      Tran_Bal.Week = Trans_YTD.Week AND Tran_Bal.Year = Trans_YTD.Year
WHERE     (ISNULL(Trans_YTD.Year, Tran_Bal.Year) IN
                          (SELECT     year
                            FROM          dbo.Current_Year));
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Account_Ref] ON dbo.[Transactions_Recent_Inter4_Current_Year] ([Account_Ref]);
CREATE INDEX [Ix_Year] ON dbo.[Transactions_Recent_Inter4_Current_Year] ([Year]);
CREATE INDEX [Ix_Week] ON dbo.[Transactions_Recent_Inter4_Current_Year] ([Week]);
';

    -- 08 - Calculate notional balances
    SET @Stage = N'08 - Calculate notional balances';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Inter_Notional'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Inter_Notional];
';
    EXEC sys.sp_executesql N'
;WITH Admin_Periods_Bal AS (
    SELECT     dbo.ADMIN_PERIODS.*
    FROM         dbo.ADMIN_PERIODS
    WHERE     (APE_ADMIN_PERIOD_TYPE = ''BAL'')
)
SELECT     dbo.Accounts.Account_Ref, SUM(Balances.ABA_NOTIONAL_BALANCE) AS Notional_Balance, Admin_Periods.APE_AYE_YEAR AS Year, 
                      Admin_Periods.APE_PERIOD_NO AS Week, CASE WHEN AccNo_Recent.ABA_RAC_ACCNO IS NULL THEN ''N'' ELSE ''Y'' END AS Acc_Bal_Recent
INTO dbo.[Transactions_Recent_Inter_Notional]
FROM         (SELECT     ABA_RAC_ACCNO, ABA_DATE, ABA_NOTIONAL_BALANCE
                       FROM          dbo.ACCOUNT_BALANCES AS ACCOUNT_BALANCES
                       WHERE      (ABA_DATE > CONVERT(DATETIME, ''2013-03-31 00:00:00'', 102))) AS Balances INNER JOIN
                      dbo.Accounts ON Balances.ABA_RAC_ACCNO = dbo.Accounts.RAC_ACCNO INNER JOIN
                      Admin_Periods_Bal AS Admin_Periods ON dbo.Accounts.REN_Code = Admin_Periods.APE_AYE_AUN_CODE LEFT OUTER JOIN
                          (SELECT     ABA_RAC_ACCNO
                            FROM          dbo.ACCOUNT_BALANCES AS ACCOUNT_BALANCES_1
                            WHERE      (ABA_DATE > CONVERT(DATETIME, ''2013-03-31 00:00:00'', 102)) AND (ABA_NOTIONAL_BALANCE <> 0)
                            GROUP BY ABA_RAC_ACCNO) AS AccNo_Recent ON dbo.Accounts.RAC_ACCNO = AccNo_Recent.ABA_RAC_ACCNO
WHERE     (dbo.Accounts.Account_Ref <> ''0'') AND (dbo.Accounts.Account_Ref <> ''1'') AND (Balances.ABA_DATE BETWEEN Admin_Periods.APE_START_DATE AND 
                      Admin_Periods.APE_END_DATE) AND (Admin_Periods.APE_AYE_YEAR >= 2013)
GROUP BY CASE WHEN AccNo_Recent.ABA_RAC_ACCNO IS NULL THEN ''N'' ELSE ''Y'' END, Admin_Periods.APE_AYE_YEAR, Admin_Periods.APE_PERIOD_NO, 
                      dbo.Accounts.Account_Ref;
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Notional_Account_Ref] ON dbo.[Transactions_Recent_Inter_Notional] ([Account_Ref]);
CREATE INDEX [Ix_Notional_Year] ON dbo.[Transactions_Recent_Inter_Notional] ([Year]);
CREATE INDEX [Ix_Notional_Week] ON dbo.[Transactions_Recent_Inter_Notional] ([Week]);
';

    -- 09a - Combine notional and actual balances
    SET @Stage = N'09a - Combine notional and actual balances';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Inter5_Current_Year'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Inter5_Current_Year];
';
    EXEC sys.sp_executesql N'
SELECT     ISNULL(Notional.Account_Ref, Inter4.Account_Ref) AS Account_Ref, ISNULL(Notional.Year, Inter4.Year) AS Year, 
                      ISNULL(Notional.Week, Inter4.Week) AS Week, ISNULL(Notional.Notional_Balance, Inter4.Balance) AS Notional_Balance, ISNULL(Inter4.Balance, 0) 
                      AS Balance, ISNULL(Inter4.Amount, 0) AS Amount, ISNULL(Inter4.Debit, 0) AS Debit, ISNULL(Inter4.Received, 0) AS Received, ISNULL(Inter4.Write_Off, 
                      0) AS Write_Off, ISNULL(Inter4.Void_Loss, 0) AS Void_Loss, ISNULL(Inter4.Gross_Debit, 0) AS Gross_Debit, ISNULL(Inter4.RENTCHARGE, 0) 
                      AS RENTCHARGE, ISNULL(Inter4.SERVICECHG, 0) AS SERVICECHG, ISNULL(Inter4.SERVICECHG_Eligible, 0) AS SERVICECHG_Eligible, 
                      ISNULL(Inter4.SUPPORTPCH, 0) AS SUPPORTPCH, ISNULL(Inter4.OTHERCHARG, 0) AS OTHERCHARG, ISNULL(Inter4.CONTRACHG, 0) AS CONTRACHG, 
                      ISNULL(Inter4.AFFORDCHG, 0) AS AFFORDCHG, ISNULL(Inter4.Debit_Ungrouped, 0) AS Debit_Ungrouped, ISNULL(Inter4.Rec_Former_Acc, 0) 
                      AS Rec_Former_Acc, ISNULL(Inter4.Rec_Current_Acc, 0) AS Rec_Current_Acc, ISNULL(Inter4.Rec_HB, 0) AS Rec_HB, ISNULL(Inter4.Rec_SP, 0) 
                      AS Rec_SP, ISNULL(Inter4.Rec_Acc_Holder, 0) AS Rec_Acc_Holder, ISNULL(Inter4.Void_Loss_Available, 0) AS Void_Loss_Available, 
                      ISNULL(Inter4.Void_Loss_Unavailable, 0) AS Void_Loss_Unavailable, ISNULL(Inter4.Gross_Debit_Standard, 0) AS Gross_Debit_Standard, 
                      ISNULL(Inter4.Debit_Adjustment, 0) AS Debit_Adjustment, ISNULL(Inter4.RENTCHARGE_Std, 0) AS RENTCHARGE_Std, ISNULL(Inter4.SERVICECHG_Std, 
                      0) AS SERVICECHG_Std, ISNULL(Inter4.SUPPORTPCH_Std, 0) AS SUPPORTPCH_Std, ISNULL(Inter4.OTHERCHARG_Std, 0) AS OTHERCHARG_Std, 
                      ISNULL(Inter4.CONTRACHG_Std, 0) AS CONTRACHG_Std, ISNULL(Inter4.AFFORDCHG_Std, 0) AS AFFORDCHG_Std, 
                      ISNULL(Inter4.Debit_Ungrouped_Std, 0) AS Debit_Ungrouped_Std, ISNULL(Inter4.RENTCHARGE_Adj, 0) AS RENTCHARGE_Adj, 
                      ISNULL(Inter4.SERVICECHG_Adj, 0) AS SERVICECHG_Adj, ISNULL(Inter4.SUPPORTPCH_Adj, 0) AS SUPPORTPCH_Adj, 
                      ISNULL(Inter4.OTHERCHARG_Adj, 0) AS OTHERCHARG_Adj, ISNULL(Inter4.CONTRACHG_Adj, 0) AS CONTRACHG_Adj, ISNULL(Inter4.AFFORDCHG_Adj, 
                      0) AS AFFORDCHG_Adj, ISNULL(Inter4.Debit_Ungrouped_Adj, 0) AS Debit_Ungrouped_Adj, ISNULL(Inter4.Void_RENTCHARGE, 0) 
                      AS Void_RENTCHARGE, ISNULL(Inter4.Void_SERVICECHG, 0) AS Void_SERVICECHG, ISNULL(Inter4.Void_SERVICECHG_Eligible, 0) 
                      AS Void_SERVICECHG_Eligible, ISNULL(Inter4.Void_SUPPORTPCH, 0) AS Void_SUPPORTPCH, ISNULL(Inter4.Void_OTHERCHARG, 0) 
                      AS Void_OTHERCHARG, ISNULL(Inter4.Void_CONTRACHG, 0) AS Void_CONTRACHG, ISNULL(Inter4.Void_AFFORDCHG, 0) AS Void_AFFORDCHG, 
                      ISNULL(Inter4.Void_Ungrouped, 0) AS Void_Ungrouped, ISNULL(Inter4.Available_RENTCHARGE_Std, 0) AS Available_RENTCHARGE_Std, 
                      ISNULL(Inter4.Available_SERVICECHG_Std, 0) AS Available_SERVICECHG_Std, ISNULL(Inter4.Available_SUPPORTPCH_Std, 0) 
                      AS Available_SUPPORTPCH_Std, ISNULL(Inter4.Available_OTHERCHARG_Std, 0) AS Available_OTHERCHARG_Std, 
                      ISNULL(Inter4.Available_CONTRACHG_Std, 0) AS Available_CONTRACHG_Std, ISNULL(Inter4.Available_AFFORDCHG_Std, 0) 
                      AS Available_AFFORDCHG_Std, ISNULL(Inter4.Available_Ungrouped_Std, 0) AS Available_Ungrouped_Std, ISNULL(Inter4.Available_RENTCHARGE_Adj, 
                      0) AS Available_RENTCHARGE_Adj, ISNULL(Inter4.Available_SERVICECHG_Adj, 0) AS Available_SERVICECHG_Adj, 
                      ISNULL(Inter4.Available_SUPPORTPCH_Adj, 0) AS Available_SUPPORTPCH_Adj, ISNULL(Inter4.Available_OTHERCHARG_Adj, 0) 
                      AS Available_OTHERCHARG_Adj, ISNULL(Inter4.Available_CONTRACHG_Adj, 0) AS Available_CONTRACHG_Adj, 
                      ISNULL(Inter4.Available_AFFORDCHG_Adj, 0) AS Available_AFFORDCHG_Adj, ISNULL(Inter4.Available_Ungrouped_Adj, 0) AS Available_Ungrouped_Adj,
                       ISNULL(Inter4.Unavailable_RENTCHARGE_Std, 0) AS Unavailable_RENTCHARGE_Std, ISNULL(Inter4.Unavailable_SERVICECHG_Std, 0) 
                      AS Unavailable_SERVICECHG_Std, ISNULL(Inter4.Unavailable_SUPPORTPCH_Std, 0) AS Unavailable_SUPPORTPCH_Std, 
                      ISNULL(Inter4.Unavailable_OTHERCHARG_Std, 0) AS Unavailable_OTHERCHARG_Std, ISNULL(Inter4.Unavailable_CONTRACHG_Std, 0) 
                      AS Unavailable_CONTRACHG_Std, ISNULL(Inter4.Unavailable_AFFORDCHG_Std, 0) AS Unavailable_AFFORDCHG_Std, 
                      ISNULL(Inter4.Unavailable_Ungrouped_Std, 0) AS Unavailable_Ungrouped_Std, ISNULL(Inter4.Unavailable_RENTCHARGE_Adj, 0) 
                      AS Unavailable_RENTCHARGE_Adj, ISNULL(Inter4.Unavailable_SERVICECHG_Adj, 0) AS Unavailable_SERVICECHG_Adj, 
                      ISNULL(Inter4.Unavailable_SUPPORTPCH_Adj, 0) AS Unavailable_SUPPORTPCH_Adj, ISNULL(Inter4.Unavailable_OTHERCHARG_Adj, 0) 
                      AS Unavailable_OTHERCHARG_Adj, ISNULL(Inter4.UNavailable_CONTRACHG_Adj, 0) AS Unavailable_CONTRACHG_Adj, 
                      ISNULL(Inter4.Unavailable_AFFORDCHG_Adj, 0) AS Unavailable_AFFORDCHG_Adj, ISNULL(Inter4.Unavailable_Ungrouped_Adj, 0) 
                      AS Unavailable_Ungrouped_Adj, ISNULL(Inter4.Amount_YTD, 0) AS Amount_YTD, ISNULL(Inter4.Debit_YTD, 0) AS Debit_YTD, 
                      ISNULL(Inter4.Received_YTD, 0) AS Received_YTD, ISNULL(Inter4.Write_Off_YTD, 0) AS Write_Off_YTD, ISNULL(Inter4.Void_Loss_YTD, 0) 
                      AS Void_Loss_YTD, ISNULL(Inter4.Gross_Debit_YTD, 0) AS Gross_Debit_YTD, ISNULL(Inter4.RENTCHARGE_YTD, 0) AS RENTCHARGE_YTD, 
                      ISNULL(Inter4.SERVICECHG_YTD, 0) AS SERVICECHG_YTD, ISNULL(Inter4.SUPPORTPCH_YTD, 0) AS SUPPORTPCH_YTD, 
                      ISNULL(Inter4.OTHERCHARG_YTD, 0) AS OTHERCHARG_YTD, ISNULL(Inter4.CONTRACHG_YTD, 0) AS CONTRACHG_YTD, 
                      ISNULL(Inter4.AFFORDCHG_YTD, 0) AS AFFORDCHG_YTD, ISNULL(Inter4.Debit_Ungrouped_YTD, 0) AS Debit_Ungrouped_YTD, 
                      ISNULL(Inter4.Rec_Former_Acc_YTD, 0) AS Rec_Former_Acc_YTD, ISNULL(Inter4.Rec_Current_Acc_YTD, 0) AS Rec_Current_Acc_YTD, 
                      ISNULL(Inter4.Rec_HB_YTD, 0) AS Rec_HB_YTD, ISNULL(Inter4.Rec_SP_YTD, 0) AS Rec_SP_YTD, ISNULL(Inter4.Rec_Acc_Holder_YTD, 0) 
                      AS Rec_Acc_Holder_YTD, ISNULL(Inter4.Void_Loss_Available_YTD, 0) AS Void_Loss_Available_YTD, ISNULL(Inter4.Void_Loss_Unavailable_YTD, 0) 
                      AS Void_Loss_Unavailable_YTD, ISNULL(Inter4.Debit_LYE, 0) AS Debit_LYE, ISNULL(Inter4.Received_LYE, 0) AS Received_LYE, 
                      ISNULL(Inter4.Write_Off_LYE, 0) AS Write_Off_LYE, ISNULL(Inter4.Balance_LYE, 0) AS Balance_LYE, 
                      CASE WHEN Balance > 0 THEN Balance ELSE 0 END AS Debit_Balance, CASE WHEN Balance < 0 THEN Balance ELSE 0 END AS Credit_Balance
INTO dbo.[Transactions_Recent_Inter5_Current_Year]
FROM         dbo.Transactions_Recent_Inter4_Current_Year AS Inter4 FULL OUTER JOIN
                      dbo.Transactions_Recent_Inter_Notional AS Notional ON Inter4.Account_Ref = Notional.Account_Ref AND Inter4.Year = Notional.Year AND 
                      Inter4.Week = Notional.Week
WHERE     (Notional.Acc_Bal_Recent = ''Y'') AND (ISNULL(Notional.Year, Inter4.Year) IN
                          (SELECT     year
                            FROM          dbo.Current_Year)) OR
                      (ISNULL(Notional.Year, Inter4.Year) IN
                          (SELECT     year
                            FROM          dbo.Current_Year AS Current_year_1)) AND (NOT (Inter4.Account_Ref IS NULL));
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Account_Ref] ON dbo.[Transactions_Recent_Inter5_Current_Year] ([Account_Ref]);
CREATE INDEX [Ix_Year] ON dbo.[Transactions_Recent_Inter5_Current_Year] ([Year]);
CREATE INDEX [Ix_Week] ON dbo.[Transactions_Recent_Inter5_Current_Year] ([Week]);
CREATE CLUSTERED COLUMNSTORE INDEX cci_Inter5CurrentYear ON dbo.Transactions_Recent_Inter5_Current_Year;
';

    -- 09b - Replace current-year rows in historical Inter6
    SET @Stage = N'09b - Replace current-year rows in historical Inter6';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
DELETE FROM dbo.Transactions_Recent_Inter6_New
WHERE [Year] IN (SELECT [Year] FROM dbo.Current_Year);

DROP INDEX IF EXISTS Ix_Account_Ref ON dbo.Transactions_Recent_Inter6_New;
DROP INDEX IF EXISTS Ix_Week ON dbo.Transactions_Recent_Inter6_New;
';
    EXEC sys.sp_executesql N'
DROP INDEX IF EXISTS Ix_Year ON dbo.Transactions_Recent_Inter6_New;
';
    EXEC sys.sp_executesql N'
;WITH Transactions_Recent_Inter_Mthly_Gross_Db AS (
    SELECT     Trans.Account_Ref, Time_Fin_Calendar.Year, Time_Fin_Calendar.Cal_Month, SUM(Trans.Gross_Debit_Standard) 
                          AS Monthly_Gross_Debit_Standard
    FROM         dbo.Transactions_Recent_Inter3 AS Trans INNER JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar ON Trans.Year = Time_Fin_Calendar.Year AND Trans.Week = Time_Fin_Calendar.Week INNER JOIN
                          dbo.Accounts ON Trans.Account_Ref = dbo.Accounts.Account_Ref
    WHERE     (dbo.Accounts.REN_Code = ''ren_monthly'')
    GROUP BY Time_Fin_Calendar.Cal_Month, Time_Fin_Calendar.Year, Trans.Account_Ref
),
Transactions_Recent_Inter_Qtrly_Gross_Db AS (
    SELECT     Trans.Account_Ref, Time_Fin_Calendar.Year, Time_Fin_Calendar.Cal_Qtr, SUM(Trans.Gross_Debit_Standard) 
                          AS Qtrly_Gross_Debit_Standard
    FROM         dbo.Transactions_Recent_Inter3 AS Trans INNER JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Time_Fin_Calendar ON Trans.Year = Time_Fin_Calendar.Year AND Trans.Week = Time_Fin_Calendar.Week INNER JOIN
                          dbo.Accounts ON Trans.Account_Ref = dbo.Accounts.Account_Ref
    WHERE     (dbo.Accounts.REN_Code IN (''RENQUARTER0A'', ''RENQUARTER0B''))
    GROUP BY Trans.Account_Ref, Time_Fin_Calendar.Year, Time_Fin_Calendar.Cal_Qtr
),
HB_HISTORY_2007_Plus AS (
    SELECT HB_His.HHI_RAC_ACCNO, HB_His.HHI_CLAIM_NO, HB_His.HHI_SOURCE, HB_His.HHI_AWARD_FROM_DATE,
                          HB_His.HHI_AWARD_TO_DATE, T1.Award_Next_Date,
                          CASE WHEN DATEADD(day, -1, Award_Next_Date) < HHI_AWARD_TO_DATE THEN DATEADD(day, -1, Award_Next_Date) WHEN Award_Next_Date IS NOT NULL AND
                          HHI_AWARD_TO_DATE IS NULL THEN DATEADD(day, -1, Award_Next_Date) ELSE HHI_AWARD_TO_DATE END AS Award_End_Date, HB_His.HHI_OVER_REC_IND,
                          HB_His.HHI_EST_UPD_IND, HB_His.HHI_CREATED_BY, HB_His.HHI_CREATED_DATE, HB_His.HHI_NAME, HB_His.HHI_REBATE,
                          HB_His.HHI_EST_REBATE, HB_His.HHI_CLAIM_SENT_DATE, HB_His.HHI_ASSESSMENT_DATE, HB_His.HHI_FORENAME, HB_His.HHI_SURNAME,
                          HB_His.HHI_RENEWAL_SENT_DATE, HB_His.HHI_RENEWAL_RETURN_DATE, HB_His.HHI_MODIFIED_BY, HB_His.HHI_MODIFIED_DATE,
                          HB_His.HHI_PCY_CODE, HB_His.HHI_PCY_HB_PERIOD, HB_His.HHI_AUN_CODE, HB_His.HHI_CLAW_BACK_AMOUNT,
                          HB_His.HHI_HB_CLAIM_STATUS
    FROM         (SELECT     HB1.HHI_RAC_ACCNO, HB1.HHI_CLAIM_NO, HB1.HHI_AWARD_FROM_DATE, MIN(HB2.HHI_AWARD_FROM_DATE)
                                                  AS Award_Next_Date
                           FROM          dbo.HB_HISTORY AS HB1 INNER JOIN
                                                  dbo.HB_HISTORY AS HB2 ON HB1.HHI_RAC_ACCNO = HB2.HHI_RAC_ACCNO AND HB1.HHI_CLAIM_NO = HB2.HHI_CLAIM_NO AND
                                                  HB1.HHI_AWARD_FROM_DATE < HB2.HHI_AWARD_FROM_DATE
                           WHERE      (HB1.HHI_SOURCE IN (''P'', ''S'')) AND (HB2.HHI_SOURCE IN (''P'', ''S''))
                           GROUP BY HB1.HHI_RAC_ACCNO, HB1.HHI_AWARD_FROM_DATE, HB1.HHI_CLAIM_NO) AS T1 RIGHT OUTER JOIN
                          dbo.Accounts INNER JOIN
                          dbo.HB_HISTORY AS HB_His ON dbo.Accounts.RAC_ACCNO = HB_His.HHI_RAC_ACCNO ON T1.HHI_CLAIM_NO = HB_His.HHI_CLAIM_NO AND
                          T1.HHI_RAC_ACCNO = HB_His.HHI_RAC_ACCNO AND T1.HHI_AWARD_FROM_DATE = HB_His.HHI_AWARD_FROM_DATE
    WHERE     (CASE WHEN DATEADD(day, -1, Award_Next_Date) < HHI_AWARD_TO_DATE THEN DATEADD(day, -1, Award_Next_Date) WHEN Award_Next_Date IS NOT NULL AND
                          HHI_AWARD_TO_DATE IS NULL THEN DATEADD(day, -1, Award_Next_Date) ELSE HHI_AWARD_TO_DATE END >= CONVERT(DATETIME, ''2007-04-01 00:00:00'',
                          102) OR
                          CASE WHEN DATEADD(day, -1, Award_Next_Date) < HHI_AWARD_TO_DATE THEN DATEADD(day, -1, Award_Next_Date) WHEN Award_Next_Date IS NOT NULL AND
                          HHI_AWARD_TO_DATE IS NULL THEN DATEADD(day, -1, Award_Next_Date) ELSE HHI_AWARD_TO_DATE END IS NULL) AND
                          (dbo.Accounts.Account_End_Date IS NULL OR
                          dbo.Accounts.Account_End_Date >= CONVERT(DATETIME, ''2007-04-01 00:00:00'', 102)) AND (HB_His.HHI_SOURCE IN (''P'', ''S''))
),
HB_Rebate_Recent_Claimant AS (
    SELECT dbo.Accounts.Account_Ref, dbo.Accounts.RAC_ACCNO, dbo.Accounts.Payment_Ref, HB_His.HHI_CLAIM_NO, HB_His.HHI_NAME,
                          HB_His.HHI_AWARD_FROM_DATE, HB_His.HHI_AWARD_TO_DATE, HB_His.Award_End_Date, dbo.Accounts.Prop_Ref, dbo.Accounts.Tenancy_Ref,
                          Cal.Year, Cal.Week, SUM(HB_His.HHI_REBATE) AS HB_Rebate
    FROM         HB_HISTORY_2007_Plus AS HB_His INNER JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal ON HB_His.HHI_AWARD_FROM_DATE < Cal.Weekly_End_Date INNER JOIN
                          dbo.Accounts ON HB_His.HHI_RAC_ACCNO = dbo.Accounts.RAC_ACCNO
    WHERE     (Cal.YTD_Inc = ''y'') AND (HB_His.Award_End_Date IS NULL) AND (Cal.Year >= 2007) OR
                          (Cal.YTD_Inc = ''y'') AND (HB_His.Award_End_Date >= Cal.Weekly_End_Date) AND (Cal.Year >= 2007)
    GROUP BY Cal.Year, Cal.Week, HB_His.HHI_CLAIM_NO, dbo.Accounts.Prop_Ref, dbo.Accounts.Tenancy_Ref, dbo.Accounts.Account_Ref,
                          dbo.Accounts.Payment_Ref, HB_His.HHI_AWARD_FROM_DATE, HB_His.HHI_AWARD_TO_DATE, HB_His.Award_End_Date, HB_His.HHI_NAME,
                          dbo.Accounts.RAC_ACCNO
),
Transactions_Recent_Inter_HB AS (
    SELECT     Account_Ref, RAC_ACCNO, Year, Week, SUM(HB_Rebate) AS HB_Rebate, SUM(HB_Rebate) * 4 AS HB_Rebate_4Wks, 
                          CONVERT(decimal(10, 2), ROUND(SUM(HB_Rebate) * 4.3333333, 2)) AS HB_Rebate_Monthly
    FROM         HB_Rebate_Recent_Claimant
    GROUP BY Account_Ref, Year, Week, RAC_ACCNO
),
Transactions_Recent_Inter_Gross AS (
    SELECT     dbo.Accounts.Account_Ref, dbo.Accounts.RAC_ACCNO, dbo.Accounts.REN_Code, Cal.Year, Cal.Week, 
                          SUM(dbo.SUMMARY_RENTS.SRE_GROSS_RENT) AS Gross_Rent, MH_Datawarehouse.dbo.Weekly_Eqv(CASE WHEN Accounts.REN_Code IN (''RENQUARTER0A'', 
                          ''RENQUARTER0B'') THEN ''REN_MONTHLY'' ELSE Accounts.REN_Code END, SUM(dbo.SUMMARY_RENTS.SRE_GROSS_RENT)) 
                          AS Gross_Rent_Wkly_Eqv
    FROM         dbo.SUMMARY_RENTS INNER JOIN
                          MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal ON dbo.SUMMARY_RENTS.SRE_START_DATE <= Cal.Weekly_End_Date INNER JOIN
                          dbo.Accounts ON dbo.SUMMARY_RENTS.SRE_RAC_ACCNO = dbo.Accounts.RAC_ACCNO
    WHERE     (Cal.Year >= 2007) AND (Cal.YTD_Inc = ''y'') AND (dbo.SUMMARY_RENTS.SRE_END_DATE IS NULL) OR
                          (Cal.Year >= 2007) AND (Cal.YTD_Inc = ''y'') AND (dbo.SUMMARY_RENTS.SRE_END_DATE >= Cal.Weekly_End_Date)
    GROUP BY Cal.Year, Cal.Week, dbo.Accounts.Account_Ref, dbo.Accounts.RAC_ACCNO, dbo.Accounts.REN_Code
),
Transactions_Recent_Inter_Net AS (
    SELECT     dbo.Accounts.Account_Ref, dbo.Accounts.REN_Code, Gross.Year, Gross.Week, Gross.Gross_Rent, Gross.Gross_Rent_Wkly_Eqv, 
                          ISNULL(HB.HB_Rebate, 0) AS HB_Rebate, CASE WHEN dbo.Accounts.REN_Code IN (''REN_WEEKLY'', ''REN_DAILY'') 
                          THEN Gross.Gross_Rent_Wkly_Eqv - ISNULL(HB.HB_Rebate, 0) WHEN dbo.Accounts.REN_Code IN (''REN_MONTHLY'', ''RENQUARTER0A'', 
                          ''RENQUARTER0B'') AND ISNULL(HB.HB_Rebate, 0) = 0 THEN Gross.Gross_Rent WHEN dbo.Accounts.REN_Code IN (''REN_MONTHLY'', 
                          ''RENQUARTER0A'', ''RENQUARTER0B'') THEN ((Gross.Gross_Rent_Wkly_Eqv - HB.HB_Rebate) * 52 / 12) END AS Net_Rent, 
                          Gross.Gross_Rent_Wkly_Eqv - ISNULL(HB.HB_Rebate, 0) AS Net_Rent_Wkly_Eqv
    FROM         dbo.Accounts INNER JOIN
                          Transactions_Recent_Inter_Gross AS Gross ON dbo.Accounts.Account_Ref = Gross.Account_Ref LEFT OUTER JOIN
                          Transactions_Recent_Inter_HB AS HB ON dbo.Accounts.Account_Ref = HB.Account_Ref AND Gross.Year = HB.Year AND Gross.Week = HB.Week
),
Admin_Periods_Bal AS (
    SELECT     dbo.ADMIN_PERIODS.*
    FROM         dbo.ADMIN_PERIODS
    WHERE     (APE_ADMIN_PERIOD_TYPE = ''BAL'')
)
INSERT INTO dbo.[Transactions_Recent_Inter6_New] (
    [Account_Ref], [Year], [Week], [Notional_Balance], [Balance], [Amount],
    [Debit], [Received], [Write_Off], [Void_Loss], [Gross_Debit], [RENTCHARGE],
    [SERVICECHG], [SERVICECHG_Eligible], [SUPPORTPCH], [OTHERCHARG], [CONTRACHG], [AFFORDCHG],
    [Debit_Ungrouped], [Rec_Former_Acc], [Rec_Current_Acc], [Rec_HB], [Rec_SP], [Rec_Acc_Holder],
    [Void_Loss_Available], [Void_Loss_Unavailable], [Gross_Debit_Standard], [Debit_Adjustment], [Debit_Balance], [Credit_Balance],
    [RENTCHARGE_Std], [SERVICECHG_Std], [SUPPORTPCH_Std], [OTHERCHARG_Std], [CONTRACHG_Std], [AFFORDCHG_Std],
    [Debit_Ungrouped_Std], [RENTCHARGE_Adj], [SERVICECHG_Adj], [SUPPORTPCH_Adj], [OTHERCHARG_Adj], [CONTRACHG_Adj],
    [AFFORDCHG_Adj], [Debit_Ungrouped_Adj], [Void_RENTCHARGE], [Void_SERVICECHG], [Void_SERVICECHG_Eligible], [Void_SUPPORTPCH],
    [Void_OTHERCHARG], [Void_CONTRACHG], [Void_AFFORDCHG], [Void_Ungrouped], [Available_RENTCHARGE_Std], [Available_SERVICECHG_Std],
    [Available_SUPPORTPCH_Std], [Available_OTHERCHARG_Std], [Available_CONTRACHG_Std], [Available_AFFORDCHG_Std], [Available_Ungrouped_Std], [Available_RENTCHARGE_Adj],
    [Available_SERVICECHG_Adj], [Available_SUPPORTPCH_Adj], [Available_OTHERCHARG_Adj], [Available_CONTRACHG_Adj], [Available_AFFORDCHG_Adj], [Available_Ungrouped_Adj],
    [Unavailable_RENTCHARGE_Std], [Unavailable_SERVICECHG_Std], [Unavailable_SUPPORTPCH_Std], [Unavailable_OTHERCHARG_Std], [Unavailable_CONTRACHG_Std], [Unavailable_AFFORDCHG_Std],
    [Unavailable_Ungrouped_Std], [Unavailable_RENTCHARGE_Adj], [Unavailable_SERVICECHG_Adj], [Unavailable_SUPPORTPCH_Adj], [Unavailable_OTHERCHARG_Adj], [Unavailable_CONTRACHG_Adj],
    [Unavailable_AFFORDCHG_Adj], [Unavailable_Ungrouped_Adj], [Gross_Rent], [Gross_Rent_Wkly_Eqv], [HB_Rebate], [Net_Rent],
    [Net_Rent_Wkly_Eqv], [Amount_YTD], [Debit_YTD], [Received_YTD], [Write_Off_YTD], [Void_Loss_YTD],
    [Gross_Debit_YTD], [RENTCHARGE_YTD], [SERVICECHG_YTD], [SUPPORTPCH_YTD], [OTHERCHARG_YTD], [CONTRACHG_YTD],
    [AFFORDCHG_YTD], [Debit_Ungrouped_YTD], [Rec_Former_Acc_YTD], [Rec_Current_Acc_YTD], [Rec_HB_YTD], [Rec_SP_YTD],
    [Rec_Acc_Holder_YTD], [Void_Loss_Available_YTD], [Void_Loss_Unavailable_YTD], [Debit_LYE], [Received_LYE], [Write_Off_LYE],
    [Balance_LYE], [Annual_Debit]
)
SELECT     Inter5.Account_Ref, Inter5.Year, Inter5.Week, Inter5.Notional_Balance, Inter5.Balance, Inter5.Amount, Inter5.Debit, 
                      Inter5.Received, Inter5.Write_Off, Inter5.Void_Loss, Inter5.Gross_Debit, Inter5.RENTCHARGE, Inter5.SERVICECHG, Inter5.SERVICECHG_Eligible, 
                      Inter5.SUPPORTPCH, Inter5.OTHERCHARG, Inter5.CONTRACHG, Inter5.AFFORDCHG, Inter5.Debit_Ungrouped, Inter5.Rec_Former_Acc, 
                      Inter5.Rec_Current_Acc, Inter5.Rec_HB, Inter5.Rec_SP, Inter5.Rec_Acc_Holder, Inter5.Void_Loss_Available, Inter5.Void_Loss_Unavailable, 
                      Inter5.Gross_Debit_Standard, Inter5.Debit_Adjustment, Inter5.Debit_Balance, Inter5.Credit_Balance, Inter5.RENTCHARGE_Std, 
                      Inter5.SERVICECHG_Std, Inter5.SUPPORTPCH_Std, Inter5.OTHERCHARG_Std, Inter5.CONTRACHG_Std, Inter5.AFFORDCHG_Std, 
                      Inter5.Debit_Ungrouped_Std, Inter5.RENTCHARGE_Adj, Inter5.SERVICECHG_Adj, Inter5.SUPPORTPCH_Adj, Inter5.OTHERCHARG_Adj, 
                      Inter5.CONTRACHG_Adj, Inter5.AFFORDCHG_Adj, Inter5.Debit_Ungrouped_Adj, Inter5.Void_RENTCHARGE, Inter5.Void_SERVICECHG, 
                      Inter5.Void_SERVICECHG_Eligible, Inter5.Void_SUPPORTPCH, Inter5.Void_OTHERCHARG, Inter5.Void_CONTRACHG, Inter5.Void_AFFORDCHG, 
                      Inter5.Void_Ungrouped, Inter5.Available_RENTCHARGE_Std, Inter5.Available_SERVICECHG_Std, Inter5.Available_SUPPORTPCH_Std, 
                      Inter5.Available_OTHERCHARG_Std, Inter5.Available_CONTRACHG_Std, Inter5.Available_AFFORDCHG_Std, Inter5.Available_Ungrouped_Std, 
                      Inter5.Available_RENTCHARGE_Adj, Inter5.Available_SERVICECHG_Adj, Inter5.Available_SUPPORTPCH_Adj, Inter5.Available_OTHERCHARG_Adj, 
                      Inter5.Available_CONTRACHG_Adj, Inter5.Available_AFFORDCHG_Adj, Inter5.Available_Ungrouped_Adj, Inter5.Unavailable_RENTCHARGE_Std, 
                      Inter5.Unavailable_SERVICECHG_Std, Inter5.Unavailable_SUPPORTPCH_Std, Inter5.Unavailable_OTHERCHARG_Std, 
                      Inter5.Unavailable_CONTRACHG_Std, Inter5.Unavailable_AFFORDCHG_Std, Inter5.Unavailable_Ungrouped_Std, 
                      Inter5.Unavailable_RENTCHARGE_Adj, Inter5.Unavailable_SERVICECHG_Adj, Inter5.Unavailable_SUPPORTPCH_Adj, 
                      Inter5.Unavailable_OTHERCHARG_Adj, Inter5.Unavailable_CONTRACHG_Adj, Inter5.Unavailable_AFFORDCHG_Adj, Inter5.Unavailable_Ungrouped_Adj, 
                      ISNULL(Inter_Net.Gross_Rent, 0) AS Gross_Rent, ISNULL(Inter_Net.Gross_Rent_Wkly_Eqv, 0) AS Gross_Rent_Wkly_Eqv, 
                      ISNULL(Inter_Net.HB_Rebate, 0) AS HB_Rebate, ISNULL(Inter_Net.Net_Rent, 0) AS Net_Rent, ISNULL(Inter_Net.Net_Rent_Wkly_Eqv, 0) 
                      AS Net_Rent_Wkly_Eqv, Inter5.Amount_YTD, Inter5.Debit_YTD, Inter5.Received_YTD, Inter5.Write_Off_YTD, Inter5.Void_Loss_YTD, 
                      Inter5.Gross_Debit_YTD, Inter5.RENTCHARGE_YTD, Inter5.SERVICECHG_YTD, Inter5.SUPPORTPCH_YTD, Inter5.OTHERCHARG_YTD, 
                      Inter5.CONTRACHG_YTD, Inter5.AFFORDCHG_YTD, Inter5.Debit_Ungrouped_YTD, Inter5.Rec_Former_Acc_YTD, Inter5.Rec_Current_Acc_YTD, 
                      Inter5.Rec_HB_YTD, Inter5.Rec_SP_YTD, Inter5.Rec_Acc_Holder_YTD, Inter5.Void_Loss_Available_YTD, Inter5.Void_Loss_Unavailable_YTD, 
                      Inter5.Debit_LYE, Inter5.Received_LYE, Inter5.Write_Off_LYE, Inter5.Balance_LYE, CASE WHEN Accounts.REN_Code IN (''REN_MONTHLY'') 
                      THEN isnull((Monthly_Gross_Debit_Standard * Cal_Months_Remain), 0) + Gross_Debit_YTD WHEN Accounts.REN_Code IN (''REN_WEEKLY'', 
                      ''REN_DAILY'') THEN (Gross_Debit_Standard * Weeks_Remain) + Gross_Debit_YTD WHEN Accounts.REN_Code IN (''RENQUARTER0A'', 
                      ''RENQUARTER0B'') THEN isnull((Qtrly_Gross_Debit_Standard * (4 - Qtrly_Db.Cal_Qtr)), 0) + Gross_Debit_YTD ELSE 0 END AS Annual_Debit
FROM         dbo.Transactions_Recent_Inter5_Current_Year AS Inter5 INNER JOIN
                      dbo.Accounts ON Inter5.Account_Ref = dbo.Accounts.Account_Ref INNER JOIN
                      Admin_Periods_Bal AS Admin_Period ON dbo.Accounts.REN_Code = Admin_Period.APE_AYE_AUN_CODE AND 
                      Inter5.Year = Admin_Period.APE_AYE_YEAR AND Inter5.Week = Admin_Period.APE_PERIOD_NO INNER JOIN
                      MH_Datawarehouse.dbo.[Time_Fin_Calendar] AS Cal ON Inter5.Year = Cal.Year AND Inter5.Week = Cal.Week LEFT OUTER JOIN
                      Transactions_Recent_Inter_Qtrly_Gross_Db AS Qtrly_Db ON Cal.Cal_Qtr = Qtrly_Db.Cal_Qtr AND Inter5.Account_Ref = Qtrly_Db.Account_Ref AND 
                      Inter5.Year = Qtrly_Db.Year LEFT OUTER JOIN
                      Transactions_Recent_Inter_Mthly_Gross_Db AS Mthly_Db ON Cal.Cal_Month = Mthly_Db.Cal_Month AND Inter5.Year = Mthly_Db.Year AND 
                      Inter5.Account_Ref = Mthly_Db.Account_Ref LEFT OUTER JOIN
                      Transactions_Recent_Inter_Net AS Inter_Net ON Inter5.Week = Inter_Net.Week AND Inter5.Year = Inter_Net.Year AND 
                      Inter5.Account_Ref = Inter_Net.Account_Ref
WHERE  -- Inter5.Year = YEAR(GETDATE()) - 1
(Inter5.Year =  (SELECT     year                           FROM          dbo.Current_Year));
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Account_Ref] ON dbo.[Transactions_Recent_Inter6_New] ([Account_Ref]);
CREATE INDEX [Ix_Year] ON dbo.[Transactions_Recent_Inter6_New] ([Year]);
CREATE INDEX [Ix_Week] ON dbo.[Transactions_Recent_Inter6_New] ([Week]);
';

    -- 10 - Build detailed staging output (all supplied years)
    SET @Stage = N'10 - Build detailed staging output (all supplied years)';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''dbo.Transactions_Recent_Account_Detail_New'', N''U'') IS NOT NULL
    DROP TABLE dbo.[Transactions_Recent_Account_Detail_New];
';
    EXEC sys.sp_executesql N'
;WITH Admin_Periods_Bal AS (
    SELECT     dbo.ADMIN_PERIODS.*
    FROM         dbo.ADMIN_PERIODS
    WHERE     (APE_ADMIN_PERIOD_TYPE = ''BAL'')
)
SELECT     Trans.Account_Ref, Trans.Year, Trans.Week, 
                      CASE WHEN dbo.Accounts.Account_End_Date < Admin_Period.APE_START_DATE THEN ''Former Account'' ELSE ''Current Account'' END AS Acc_Status_At_Time,
                       Trans.Notional_Balance, Trans.Balance, Trans.Amount, Trans.Debit, Trans.Received, Trans.Write_Off, Trans.Void_Loss, Trans.Gross_Debit, 
                      Trans.RENTCHARGE, Trans.SERVICECHG, Trans.SERVICECHG_Eligible, Trans.SUPPORTPCH, Trans.OTHERCHARG, Trans.CONTRACHG, 
                      Trans.AFFORDCHG, Trans.Debit_Ungrouped, Trans.Rec_Former_Acc, Trans.Rec_Current_Acc, Trans.Rec_HB, Trans.Rec_SP, Trans.Rec_Acc_Holder, 
                      Trans.Void_Loss_Available, Trans.Void_Loss_Unavailable, Trans.Gross_Debit_Standard, Trans.Debit_Adjustment, Trans.Debit_Balance, 
                      Trans.Credit_Balance, Trans.RENTCHARGE_Std, Trans.SERVICECHG_Std, Trans.SUPPORTPCH_Std, Trans.OTHERCHARG_Std, 
                      Trans.CONTRACHG_Std, Trans.AFFORDCHG_Std, Trans.Debit_Ungrouped_Std, Trans.RENTCHARGE_Adj, Trans.SERVICECHG_Adj, 
                      Trans.SUPPORTPCH_Adj, Trans.OTHERCHARG_Adj, Trans.CONTRACHG_Adj, Trans.AFFORDCHG_Adj, Trans.Debit_Ungrouped_Adj, 
                      Trans.Void_RENTCHARGE, Trans.Void_SERVICECHG, Trans.Void_SERVICECHG_Eligible, Trans.Void_SUPPORTPCH, Trans.Void_OTHERCHARG, 
                      Trans.Void_CONTRACHG, Trans.Void_AFFORDCHG, Trans.Void_Ungrouped, Trans.Available_RENTCHARGE_Std, Trans.Available_SERVICECHG_Std, 
                      Trans.Available_SUPPORTPCH_Std, Trans.Available_OTHERCHARG_Std, Trans.Available_CONTRACHG_Std, Trans.Available_AFFORDCHG_Std, 
                      Trans.Available_Ungrouped_Std, Trans.Available_RENTCHARGE_Adj, Trans.Available_SERVICECHG_Adj, Trans.Available_SUPPORTPCH_Adj, 
                      Trans.Available_OTHERCHARG_Adj, Trans.Available_CONTRACHG_Adj, Trans.Available_AFFORDCHG_Adj, Trans.Available_Ungrouped_Adj, 
                      Trans.Unavailable_RENTCHARGE_Std, Trans.Unavailable_SERVICECHG_Std, Trans.Unavailable_SUPPORTPCH_Std, 
                      Trans.Unavailable_OTHERCHARG_Std, Trans.Unavailable_CONTRACHG_Std, Trans.Unavailable_AFFORDCHG_Std, 
                      Trans.Unavailable_Ungrouped_Std, Trans.Unavailable_RENTCHARGE_Adj, Trans.Unavailable_SERVICECHG_Adj, 
                      Trans.Unavailable_SUPPORTPCH_Adj, Trans.Unavailable_OTHERCHARG_Adj, Trans.Unavailable_CONTRACHG_Adj, 
                      Trans.Unavailable_AFFORDCHG_Adj, Trans.Unavailable_Ungrouped_Adj, Trans.Gross_Rent, Trans.Gross_Rent_Wkly_Eqv, Trans.HB_Rebate, 
                      Trans.Net_Rent, Trans.Net_Rent_Wkly_Eqv, Trans.Amount_YTD, Trans.Debit_YTD, Trans.Received_YTD, Trans.Write_Off_YTD, 
                      Trans.Void_Loss_YTD, Trans.Gross_Debit_YTD, Trans.RENTCHARGE_YTD, Trans.SERVICECHG_YTD, Trans.SUPPORTPCH_YTD, 
                      Trans.OTHERCHARG_YTD, Trans.CONTRACHG_YTD, Trans.AFFORDCHG_YTD, Trans.Debit_Ungrouped_YTD, Trans.Rec_Former_Acc_YTD, 
                      Trans.Rec_Current_Acc_YTD, Trans.Rec_HB_YTD, Trans.Rec_SP_YTD, Trans.Rec_Acc_Holder_YTD, Trans.Void_Loss_Available_YTD, 
                      Trans.Void_Loss_Unavailable_YTD, Trans.Debit_LYE, Trans.Received_LYE, Trans.Write_Off_LYE, Trans.Balance_LYE, Trans.Annual_Debit, 
                      CASE WHEN dbo.Accounts.Account_End_Date < Admin_Period.APE_START_DATE THEN Trans.Debit_Balance ELSE 0 END AS Debit_Balance_Former_Acc,
                       CASE WHEN dbo.Accounts.Account_End_Date < Admin_Period.APE_START_DATE THEN Trans.Credit_Balance ELSE 0 END AS Credit_Balance_Former_Acc,
                       CASE WHEN dbo.Accounts.Account_End_Date < Admin_Period.APE_START_DATE THEN 0 ELSE Trans.Debit_Balance END AS Debit_Balance_Current_Acc,
                       CASE WHEN dbo.Accounts.Account_End_Date < Admin_Period.APE_START_DATE THEN 0 ELSE Trans.Credit_Balance END AS Credit_Balance_Current_Acc
INTO dbo.[Transactions_Recent_Account_Detail_New]
FROM         dbo.Transactions_Recent_Inter6_New AS Trans INNER JOIN
                      Admin_Periods_Bal AS Admin_Period ON Trans.Year = Admin_Period.APE_AYE_YEAR AND 
                      Trans.Week = Admin_Period.APE_PERIOD_NO INNER JOIN
                      dbo.Accounts ON Trans.Account_Ref = dbo.Accounts.Account_Ref AND Admin_Period.APE_AYE_AUN_CODE = dbo.Accounts.REN_Code
WHERE     (Trans.Year >= 2012);
';
    EXEC sys.sp_executesql N'
CREATE INDEX [Ix_Account_Ref] ON dbo.[Transactions_Recent_Account_Detail_New] ([Account_Ref]);
CREATE INDEX [Ix_Year] ON dbo.[Transactions_Recent_Account_Detail_New] ([Year]);
CREATE INDEX [Ix_Week] ON dbo.[Transactions_Recent_Account_Detail_New] ([Week]);
';

    -- 11 - Publish detailed data to the warehouse
    SET @Stage = N'11 - Publish detailed data to the warehouse';
    RAISERROR(N'%s', 0, 1, @Stage) WITH NOWAIT;
    EXEC sys.sp_executesql N'
IF OBJECT_ID(N''MH_Datawarehouse.dbo.Transactions_Recent_Account_Detail'', N''U'') IS NOT NULL
    DROP TABLE MH_Datawarehouse.dbo.Transactions_Recent_Account_Detail;
';
    EXEC sys.sp_executesql N'
SELECT *
INTO MH_Datawarehouse.dbo.Transactions_Recent_Account_Detail
FROM dbo.Transactions_Recent_Account_Detail_New;
';

    COMMIT TRANSACTION;
    RAISERROR(N'Combined transaction refresh completed successfully.', 0, 1) WITH NOWAIT;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    SELECT @Stage AS FailedStage,
           ERROR_NUMBER() AS ErrorNumber,
           ERROR_LINE() AS ErrorLine,
           ERROR_MESSAGE() AS ErrorMessage;
    THROW;
END CATCH;
