import { uploadValidatedImage, validateRasterFile } from '@/lib/rasterUploads';
import { csvCell } from '@/utils/csvExport';
import { readCompleteQuery } from './admin.reporting';
import { deleteAdminRecord, requireSavedRow } from './admin.mutations';
import { supabaseRuntime as supabase, isSupabaseConfigured } from '@/lib/supabase';
import { notifyExamsUpdated } from '@/lib/dataSync';
import { withApiCache } from '@/services/apiCache';
import { catalogApi } from '@/services/domains/catalog';
import { getTestAssignedQuestions, saveTestQuestions } from './admin.testQuestions';
import { getAllAdminQuestionIds } from './admin.questions';
import {
  localChapters,
  localExams,
  localSubjects,
  localTestQuestions,
  localTestSeries,
  localTests,
} from '@/services/domains/localStore';
import type {
  MockTest,
  PublishValidationResult,
  Question,
  StudentAttemptExportRow,
  TestQuestionAssignment,
} from '@/types';
import type { QuestionRow } from '@/services/domains/localStore';
import type { Tables } from '@/types/database.generated';
import type { TestWithRefsRow } from './catalog.tests';
import { hasExamStage, stageFromDb, stageFromText, stageToDb } from '@/lib/examStage';

/** A `test_attempts` row, optionally with the student's profile embedded. */
type AttemptWithProfileRow = Tables<'test_attempts'> & {
  profiles?: { full_name: string | null; email: string | null } | null;
};

/** One attempt on a test, as listed in the admin test details drawer and export. */
export interface AdminTestAttemptSummary {
  id: string;
  rank: number;
  userId: string;
  userName: string;
  userEmail: string;
  score: number;
  totalMarks: number;
  accuracy: number;
  correctCount: number;
  wrongCount: number;
  skippedCount: number;
  timeSpentSeconds: number;
  status: string;
  createdAt: string;
}

/** Section of the admin API: tests (split from domains/admin.ts, same behaviour). */
// --------------------------------------------------------------------------
// TESTS API
// --------------------------------------------------------------------------
/** Upload custom test icon to Supabase storage with robust bucket fallback */
export async function uploadTestIcon(file: File, _testId: string = 'custom'): Promise<string> {
  validateRasterFile(file, 'banners');
  if (isSupabaseConfigured) return uploadValidatedImage(file, 'banners');
  return new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result as string);
    reader.onerror = () => reject(new Error('Image read failed'));
    reader.readAsDataURL(file);
  });
}

export async function getAllAdminTests(filter?: {
  examId?: string;
  subjectId?: string;
  chapterId?: string;
  testSeriesId?: string;
  testType?: string;
  status?: string;
  /** Also return Live Test papers (hidden everywhere else until released to practice). */
  includeLiveOnly?: boolean;
}): Promise<MockTest[]> {
  const { includeLiveOnly, ...query } = filter || {};
  const hasFilter = Object.values(query).some(Boolean);
  const tests = hasFilter
    ? await fetchAdminTests(query)
    : await withApiCache('all_admin_tests', () => fetchAdminTests(query), 60_000);
  return includeLiveOnly ? tests : tests.filter((t) => !t.isLiveOnly);
}

async function fetchAdminTests(filter?: {
  examId?: string;
  subjectId?: string;
  chapterId?: string;
  testSeriesId?: string;
  testType?: string;
  status?: string;
}): Promise<MockTest[]> {
  if (!isSupabaseConfigured) {
    let tests = [...localTests];
    if (filter) {
      if (filter.examId) tests = tests.filter((t) => t.examId === filter.examId);
      if (filter.subjectId) tests = tests.filter((t) => t.subjectId === filter.subjectId);
      if (filter.chapterId) tests = tests.filter((t) => t.chapterId === filter.chapterId);
      if (filter.testSeriesId) tests = tests.filter((t) => t.testSeriesId === filter.testSeriesId);
      if (filter.testType) tests = tests.filter((t) => t.testType === filter.testType);
      if (filter.status) tests = tests.filter((t) => t.status === filter.status);
    }
    return tests.map((t) => {
      const exam = localExams.find((e) => e.id === t.examId);
      const subject = localSubjects.find((s) => s.id === t.subjectId);
      const chapter = localChapters.find((c) => c.id === t.chapterId);
      const series = localTestSeries.find((s) => s.id === t.testSeriesId);
      return {
        ...t,
        examTitle: exam?.title,
        subjectName: subject?.name,
        chapterName: chapter?.name,
        testSeriesTitle: series?.title,
      };
    });
  }

  let query = supabase
    .from('tests')
    .select(
      `
      *,
      exams:exam_id (title),
      subjects:subject_id (name),
      chapters:chapter_id (name),
      test_series:test_series_id (title)
    `,
      { count: 'exact' }
    )
    .order('created_at', { ascending: false });

  if (filter?.examId) query = query.eq('exam_id', filter.examId);
  if (filter?.subjectId) query = query.eq('subject_id', filter.subjectId);
  if (filter?.chapterId) query = query.eq('chapter_id', filter.chapterId);
  if (filter?.testSeriesId) query = query.eq('test_series_id', filter.testSeriesId);
  if (filter?.testType) query = query.eq('test_type', filter.testType);
  if (filter?.status) query = query.eq('status', filter.status);

  const data = await readCompleteQuery(() => query.order('id', { ascending: true }));

  if (!data || data.length === 0) {
    return [];
  }

  return (data as TestWithRefsRow[]).map((row) => ({
    id: row.id,
    iconUrl: row.icon_url || undefined,
    examId: row.exam_id ?? undefined,
    subjectId: row.subject_id ?? undefined,
    chapterId: row.chapter_id ?? undefined,
    testSeriesId: row.test_series_id ?? undefined,
    title: row.title,
    slug: row.slug,
    description: row.description ?? undefined,
    testType: row.test_type as MockTest['testType'],
    year: row.year ? Number(row.year) : undefined,
    paperName: row.paper_name ?? undefined,
    stage: row.stage === undefined ? undefined : stageFromDb(row.stage),
    shift: row.shift ?? undefined,
    setName: row.set_name ?? undefined,
    examDate: row.exam_date ?? undefined,
    durationMinutes: row.duration_minutes,
    totalQuestions: row.total_questions,
    totalMarks: Number(row.total_marks),
    passingMarks: Number(row.passing_marks),
    negativeMarking: Number(row.negative_marking),
    isPremium: row.is_premium,
    orderIndex: row.order_index,
    isActive: row.is_active,
    isLiveOnly: Boolean(row.is_live_only),
    status: (row.status as 'draft' | 'published' | 'archived') || 'published',
    examTitle: row.exams?.title || undefined,
    subjectName: row.subjects?.name || undefined,
    chapterName: row.chapters?.name || undefined,
    testSeriesTitle: row.test_series?.title || undefined,
  }));
}

export async function getSeriesTests(testSeriesId: string): Promise<MockTest[]> {
  return getAllAdminTests({ testSeriesId });
}

export async function assignTestToSeries(
  testId: string,
  testSeriesId: string | null
): Promise<void> {
  if (!isSupabaseConfigured) {
    const idx = localTests.findIndex((t) => t.id === testId);
    if (idx !== -1) {
      localTests[idx].testSeriesId = testSeriesId || undefined;
    }
    notifyExamsUpdated();
    return;
  }

  const { data, error } = await supabase
    .from('tests')
    .update({ test_series_id: testSeriesId })
    .eq('id', testId)
    .select('id')
    .maybeSingle();
  requireSavedRow({ data, error }, testId);

  if (error) {
    throw new Error(error.message);
  }
  notifyExamsUpdated();
}

export async function getTestById(testId: string): Promise<MockTest | null> {
  if (!isSupabaseConfigured) {
    const mockFound = localTests.find((t) => t.id === testId);
    return mockFound || null;
  }

  const { data, error } = await supabase
    .from('tests')
    .select(
      `
      *,
      exams:exam_id (title),
      subjects:subject_id (name),
      chapters:chapter_id (name),
      test_series:test_series_id (title)
    `
    )
    .eq('id', testId)
    .maybeSingle();

  if (error) throw new Error(error.message);
  if (!data) return null;

  const row = data as TestWithRefsRow;
  return {
    id: row.id,
    iconUrl: row.icon_url || undefined,
    examId: row.exam_id ?? undefined,
    subjectId: row.subject_id ?? undefined,
    chapterId: row.chapter_id ?? undefined,
    testSeriesId: row.test_series_id ?? undefined,
    title: row.title,
    slug: row.slug,
    description: row.description ?? undefined,
    testType: row.test_type as MockTest['testType'],
    year: row.year ? Number(row.year) : undefined,
    paperName: row.paper_name ?? undefined,
    stage: row.stage === undefined ? undefined : stageFromDb(row.stage),
    shift: row.shift ?? undefined,
    setName: row.set_name ?? undefined,
    examDate: row.exam_date ?? undefined,
    durationMinutes: row.duration_minutes,
    totalQuestions: row.total_questions,
    totalMarks: Number(row.total_marks),
    passingMarks: Number(row.passing_marks),
    negativeMarking: Number(row.negative_marking),
    isPremium: row.is_premium,
    orderIndex: row.order_index,
    isActive: row.is_active,
    isLiveOnly: Boolean(row.is_live_only),
    status: (row.status as 'draft' | 'published' | 'archived') || 'published',
    examTitle: row.exams?.title || undefined,
    subjectName: row.subjects?.name || undefined,
    chapterName: row.chapters?.name || undefined,
    testSeriesTitle: row.test_series?.title || undefined,
  };
}

/** PostgREST / Postgres error for a tests table that has no stage column yet. */
const isMissingStageColumn = (message: string) =>
  /'stage' column|column "?(tests\.)?stage"? does not exist/i.test(message);

export async function createTest(
  testData: Omit<MockTest, 'id' | 'status'> & { status?: 'draft' | 'published' | 'archived' }
): Promise<MockTest> {
  const slug =
    testData.slug ||
    testData.title
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/(^-|-$)/g, '');
  const id = `test-${slug}-${Date.now().toString().slice(-4)}`;
  // A test is always created as a draft and only published through publish validation, so a
  // test can never go live without questions (or with missing links).
  const wantsPublish = testData.status === 'published';
  const initialStatus = wantsPublish ? 'draft' : testData.status || 'draft';
  const initialActive = wantsPublish ? false : (testData.isActive ?? true);

  // Required links per test type (mirrors the tests_type_required_links constraint).
  if ((testData.testType === 'full_mock' || testData.testType === 'pyq') && !testData.examId)
    throw new Error(
      testData.testType === 'pyq'
        ? 'Official PYQ tests must be linked to an Exam.'
        : 'Full Mock tests must be linked to an Exam.'
    );
  if (testData.testType === 'topic' && (!testData.subjectId || !testData.chapterId))
    throw new Error('Topic Tests must be linked to a Subject and a Topic.');

  if (!isSupabaseConfigured) {
    const newTest: MockTest = {
      id,
      ...testData,
      slug,
      status: initialStatus,
      isActive: initialActive,
    };
    localTests.unshift(newTest);
    notifyExamsUpdated();
    if (wantsPublish && (await publishTest(id)).success) return (await getTestById(id)) ?? newTest;
    return newTest;
  }

  const insertPayload: Record<string, unknown> = {
    id,
    exam_id: testData.examId || null,
    subject_id: testData.subjectId || null,
    chapter_id: testData.chapterId || null,
    test_series_id: testData.testSeriesId || null,
    title: testData.title,
    slug,
    description: testData.description || null,
    test_type: testData.testType,
    year: testData.year || null,
    paper_name: testData.paperName || null,
    shift: testData.shift || null,
    set_name: testData.setName || null,
    exam_date: testData.examDate || null,
    duration_minutes: testData.durationMinutes,
    total_questions: testData.totalQuestions || 0,
    total_marks: testData.totalMarks || 0,
    passing_marks: testData.passingMarks || 0,
    // Negative marking is optional and set at test creation (Full Mock / PYQ only).
    negative_marking: testData.negativeMarking ?? 0,
    is_premium: testData.isPremium ?? false,
    order_index: testData.orderIndex || 0,
    is_active: initialActive,
    status: initialStatus,
    icon_url: testData.iconUrl || null,
  };
  // Only sent for Live Test papers, so regular test creation does not depend on the column.
  if (testData.isLiveOnly) insertPayload.is_live_only = true;
  // Prelims / Mains of a Full Mock or PYQ: the chosen stage, else the one its paper name or
  // title names. Only sent when there is one, so creation does not depend on the column.
  const newStage = hasExamStage(testData.testType)
    ? stageToDb(testData.stage ?? stageFromText(testData))
    : null;
  if (newStage) insertPayload.stage = newStage;

  const selectCols = `
    *,
    exams:exam_id (title),
    subjects:subject_id (name),
    chapters:chapter_id (name),
    test_series:test_series_id (title)
  `;

  let insertRes = await supabase.from('tests').insert(insertPayload).select(selectCols).single();

  // Resilience: if target DB does not have icon_url column yet, retry without icon_url
  if (insertRes.error && insertRes.error.message.includes('icon_url')) {
    if (testData.iconUrl)
      throw new Error(
        'Test icon storage is unavailable. Apply the tests icon_url migration before saving an icon.'
      );
    delete insertPayload.icon_url;
    insertRes = await supabase.from('tests').insert(insertPayload).select(selectCols).single();
  }

  // Resilience: a database without the stage column yet still gets the test; the paper name
  // carries the stage for it.
  if (insertRes.error && isMissingStageColumn(insertRes.error.message)) {
    delete insertPayload.stage;
    insertRes = await supabase.from('tests').insert(insertPayload).select(selectCols).single();
  }

  const { data, error } = insertRes;

  if (error) {
    throw new Error(error.message);
  }

  // Sync extra exam associations
  const allAssocExams = Array.from(
    new Set(
      [testData.examId, ...(testData.associatedExamIds || [])].filter((x): x is string =>
        Boolean(x)
      )
    )
  );
  if (allAssocExams.length > 0) {
    // Confirmed RPC write: a silent failure would hide the test from its exams.
    try {
      await catalogApi.syncTestExamAssociations(id, allAssocExams);
    } catch (assocError) {
      throw new Error(
        `Test "${testData.title}" was created, but its exam links were not saved: ${
          assocError instanceof Error ? assocError.message : 'unknown error'
        }. Edit the test to retry.`
      );
    }
  }

  const row = data as TestWithRefsRow;
  if (testData.iconUrl && row.icon_url !== testData.iconUrl)
    throw new Error('The backend did not confirm the saved test icon.');
  notifyExamsUpdated();
  // Publish only if the new test passes the same validation as the Publish action; otherwise
  // it stays a draft (shown as such in the list) until its questions are added.
  if (wantsPublish && (await publishTest(row.id)).success) {
    const published = await getTestById(row.id);
    if (published) return published;
  }
  return {
    id: row.id,
    iconUrl: row.icon_url || undefined,
    examId: row.exam_id ?? undefined,
    subjectId: row.subject_id ?? undefined,
    chapterId: row.chapter_id ?? undefined,
    testSeriesId: row.test_series_id ?? undefined,
    title: row.title,
    slug: row.slug,
    description: row.description ?? undefined,
    testType: row.test_type as MockTest['testType'],
    year: row.year ? Number(row.year) : undefined,
    paperName: row.paper_name ?? undefined,
    stage: row.stage === undefined ? undefined : stageFromDb(row.stage),
    shift: row.shift ?? undefined,
    setName: row.set_name ?? undefined,
    examDate: row.exam_date ?? undefined,
    durationMinutes: row.duration_minutes,
    totalQuestions: row.total_questions,
    totalMarks: Number(row.total_marks),
    passingMarks: Number(row.passing_marks),
    negativeMarking: Number(row.negative_marking),
    isPremium: row.is_premium,
    orderIndex: row.order_index,
    isActive: row.is_active,
    isLiveOnly: Boolean(row.is_live_only),
    status: (row.status as 'draft' | 'published' | 'archived') || 'draft',
    examTitle: row.exams?.title || undefined,
    subjectName: row.subjects?.name || undefined,
    chapterName: row.chapters?.name || undefined,
    testSeriesTitle: row.test_series?.title || undefined,
  };
}

export async function updateTest(id: string, updates: Partial<MockTest>): Promise<MockTest> {
  // Students only see tests that are both published AND active (RLS), so keep the two in step.
  if (updates.status !== undefined) {
    updates = { ...updates, isActive: updates.status === 'published' };
  }
  if (!isSupabaseConfigured) {
    const idx = localTests.findIndex((t) => t.id === id);
    if (idx !== -1) {
      localTests[idx] = { ...localTests[idx], ...updates };
    }
    notifyExamsUpdated();
    return localTests[idx] || (updates as MockTest);
  }

  const payload: Record<string, unknown> = {};
  if (updates.examId !== undefined) payload.exam_id = updates.examId || null;
  if (updates.subjectId !== undefined) payload.subject_id = updates.subjectId || null;
  if (updates.chapterId !== undefined) payload.chapter_id = updates.chapterId || null;
  if (updates.topicId !== undefined) payload.chapter_id = updates.topicId || null;
  if (updates.testSeriesId !== undefined) payload.test_series_id = updates.testSeriesId || null;
  if (updates.title !== undefined) payload.title = updates.title;
  if (updates.slug !== undefined) payload.slug = updates.slug;
  if (updates.description !== undefined) payload.description = updates.description;
  if (updates.testType !== undefined) payload.test_type = updates.testType;
  if (updates.year !== undefined) payload.year = updates.year || null;
  if (updates.paperName !== undefined) payload.paper_name = updates.paperName || null;
  if (updates.stage !== undefined) payload.stage = stageToDb(updates.stage);
  if (updates.shift !== undefined) payload.shift = updates.shift || null;
  if (updates.setName !== undefined) payload.set_name = updates.setName || null;
  if (updates.examDate !== undefined) payload.exam_date = updates.examDate || null;
  if (updates.durationMinutes !== undefined) payload.duration_minutes = updates.durationMinutes;
  if (updates.totalQuestions !== undefined) payload.total_questions = updates.totalQuestions;
  if (updates.totalMarks !== undefined) payload.total_marks = updates.totalMarks;
  if (updates.passingMarks !== undefined) payload.passing_marks = updates.passingMarks;
  if (updates.negativeMarking !== undefined) payload.negative_marking = updates.negativeMarking;
  if (updates.isPremium !== undefined) payload.is_premium = updates.isPremium;
  if (updates.orderIndex !== undefined) payload.order_index = updates.orderIndex;
  if (updates.isActive !== undefined) payload.is_active = updates.isActive;
  if (updates.status !== undefined) payload.status = updates.status;
  if (updates.iconUrl !== undefined) payload.icon_url = updates.iconUrl || null;
  if (updates.isLiveOnly !== undefined) payload.is_live_only = updates.isLiveOnly;

  const selectCols = `
    *,
    exams:exam_id (title),
    subjects:subject_id (name),
    chapters:chapter_id (name),
    test_series:test_series_id (title)
  `;

  let updateRes = await supabase
    .from('tests')
    .update(payload)
    .eq('id', id)
    .select(selectCols)
    .single();

  // Resilience: if target DB does not have icon_url column yet, retry without icon_url
  if (updateRes.error && updateRes.error.message.includes('icon_url')) {
    if (updates.iconUrl !== undefined)
      throw new Error(
        'Test icon storage is unavailable. Apply the tests icon_url migration before changing an icon.'
      );
    delete payload.icon_url;
    updateRes = await supabase
      .from('tests')
      .update(payload)
      .eq('id', id)
      .select(selectCols)
      .single();
  }

  // Resilience: a database without the stage column yet keeps the other changes; the paper
  // name carries the stage for it.
  if (updateRes.error && isMissingStageColumn(updateRes.error.message)) {
    delete payload.stage;
    if (Object.keys(payload).length === 0)
      throw new Error('Prelims / Mains cannot be saved yet. Apply the tests stage migration.');
    updateRes = await supabase
      .from('tests')
      .update(payload)
      .eq('id', id)
      .select(selectCols)
      .single();
  }

  const { data, error } = updateRes;

  if (error) {
    throw new Error(error.message);
  }

  if (updates.associatedExamIds !== undefined) {
    await catalogApi.syncTestExamAssociations(id, updates.associatedExamIds);
  }

  const row = data as TestWithRefsRow;
  if (updates.iconUrl !== undefined && (row.icon_url || '') !== (updates.iconUrl || ''))
    throw new Error('The backend did not confirm the saved test icon.');
  notifyExamsUpdated();
  return {
    id: row.id,
    iconUrl: row.icon_url || undefined,
    examId: row.exam_id ?? undefined,
    subjectId: row.subject_id ?? undefined,
    chapterId: row.chapter_id ?? undefined,
    testSeriesId: row.test_series_id ?? undefined,
    title: row.title,
    slug: row.slug,
    description: row.description ?? undefined,
    testType: row.test_type as MockTest['testType'],
    year: row.year ? Number(row.year) : undefined,
    paperName: row.paper_name ?? undefined,
    stage: row.stage === undefined ? undefined : stageFromDb(row.stage),
    shift: row.shift ?? undefined,
    setName: row.set_name ?? undefined,
    examDate: row.exam_date ?? undefined,
    durationMinutes: row.duration_minutes,
    totalQuestions: row.total_questions,
    totalMarks: Number(row.total_marks),
    passingMarks: Number(row.passing_marks),
    negativeMarking: Number(row.negative_marking),
    isPremium: row.is_premium,
    orderIndex: row.order_index,
    isActive: row.is_active,
    isLiveOnly: Boolean(row.is_live_only),
    status: (row.status as 'draft' | 'published' | 'archived') || 'published',
    examTitle: row.exams?.title || undefined,
    subjectName: row.subjects?.name || undefined,
    chapterName: row.chapters?.name || undefined,
    testSeriesTitle: row.test_series?.title || undefined,
  };
}

export async function deleteTest(id: string): Promise<boolean> {
  if (!isSupabaseConfigured) {
    const i = localTests.findIndex((e) => e.id === id);
    if (i < 0) throw new Error('Record not found.');
    localTests.splice(i, 1);
    notifyExamsUpdated();
    return true;
  }
  const deleted = await deleteAdminRecord('tests', id);
  notifyExamsUpdated();
  return deleted;
}

/**
 * Permanently delete an archived test, including its attempts and results (super admin
 * only, refused while an upcoming or running Live Test uses it). For trial papers that
 * deleteTest refuses because they were attempted.
 */
export async function deleteArchivedTest(
  id: string
): Promise<{ success: true; attemptsDeleted: number }> {
  if (!isSupabaseConfigured) {
    const i = localTests.findIndex((e) => e.id === id);
    if (i < 0) throw new Error('Test not found; nothing was deleted');
    if (localTests[i].status !== 'archived')
      throw new Error('Only archived tests can be permanently deleted. Archive this test first.');
    localTests.splice(i, 1);
    notifyExamsUpdated();
    return { success: true, attemptsDeleted: 0 };
  }
  const { data, error } = await supabase.rpc('admin_delete_archived_test', { p_test_id: id });
  if (error) throw new Error(error.message);
  if (data?.success !== true || data?.deleted_id !== id)
    throw new Error('Deletion was not confirmed. The test may be missing or protected.');
  notifyExamsUpdated();
  return { success: true, attemptsDeleted: Number(data.attempts_deleted ?? 0) };
}

export async function duplicateTest(id: string): Promise<MockTest | null> {
  const existing = await getTestById(id);
  if (!existing) return null;

  // Extra exam associations live in the test_exams junction, not on the tests row.
  let associatedExamIds = existing.associatedExamIds;
  if (isSupabaseConfigured) {
    const { data: assocRows, error: assocError } = await supabase
      .from('test_exams')
      .select('exam_id')
      .eq('test_id', id);
    if (assocError) throw new Error(assocError.message);
    associatedExamIds = (assocRows || []).map((r: { exam_id: string }) => String(r.exam_id));
  }

  const newTest = await createTest({
    title: `${existing.title} (Copy)`,
    slug: `${existing.slug || 'test'}-copy-${Date.now()}`,
    description: existing.description,
    examId: existing.examId,
    subjectId: existing.subjectId,
    chapterId: existing.chapterId,
    topicId: existing.topicId,
    durationMinutes: existing.durationMinutes,
    totalMarks: existing.totalMarks,
    passingMarks: existing.passingMarks,
    negativeMarking: existing.negativeMarking,
    isPremium: existing.isPremium,
    testType: existing.testType,
    // The real count is written by save_test_questions once the questions are copied below.
    totalQuestions: 0,
    orderIndex: (existing.orderIndex || 1) + 1,
    isActive: false,
    year: existing.year,
    paperName: existing.paperName,
    stage: existing.stage,
    shift: existing.shift,
    setName: existing.setName,
    examDate: existing.examDate,
    testSeriesId: existing.testSeriesId,
    iconUrl: existing.iconUrl,
    associatedExamIds,
    // A copy of a Live Test paper stays a Live Test paper.
    isLiveOnly: existing.isLiveOnly,
    status: 'draft',
  });

  const qAssigned = await getTestAssignedQuestions(id);
  if (qAssigned && qAssigned.length > 0) {
    const result = await saveTestQuestions(
      newTest.id,
      qAssigned.map((q: TestQuestionAssignment, idx: number) => ({
        questionId: q.questionId,
        orderIndex: idx + 1,
        marks: q.marks,
        negativeMarks: q.negativeMarks,
      }))
    );
    if (!result.success) {
      throw new Error(
        `The copy "${newTest.title}" was created as a draft, but its questions could not be copied: ${
          result.error || 'unknown error'
        }`
      );
    }
    return (await getTestById(newTest.id)) ?? newTest;
  }

  return newTest;
}

export async function getTestAttempts(testId: string): Promise<AdminTestAttemptSummary[]> {
  if (!isSupabaseConfigured) {
    return [];
  }
  // Page through every attempt (PostgREST caps a single response at 1000 rows); the id
  // tiebreaker keeps page boundaries stable between equal scores.
  const readAttempts = (columns: string) =>
    readCompleteQuery(() =>
      supabase
        .from('test_attempts')
        .select(columns, { count: 'exact' })
        .eq('test_id', testId)
        .order('score', { ascending: false })
        .order('id', { ascending: true })
    );
  let data: AttemptWithProfileRow[] = [];
  let error: unknown = null;
  try {
    data = (await readAttempts(
      'id, user_id, score, total_marks, accuracy, correct_count, wrong_count, skipped_count, time_spent_seconds, status, created_at, profiles(full_name, email)'
    )) as AttemptWithProfileRow[];
  } catch (err) {
    error = err;
  }

  if (error) {
    const fallbackData = await readAttempts('*');
    return (fallbackData as AttemptWithProfileRow[]).map((d, idx) => ({
      id: d.id,
      rank: idx + 1,
      userId: d.user_id,
      userName: 'Student Candidate',
      userEmail: '',
      score: Number(d.score || 0),
      totalMarks: Number(d.total_marks || 0),
      accuracy: Number(d.accuracy || 0),
      correctCount: Number(d.correct_count || 0),
      wrongCount: Number(d.wrong_count || 0),
      skippedCount: Number(d.skipped_count || 0),
      timeSpentSeconds: Number(d.time_spent_seconds || 0),
      status: d.status || 'completed',
      createdAt: d.created_at,
    }));
  }

  return (data || []).map((d, idx) => ({
    id: d.id,
    rank: idx + 1,
    userId: d.user_id,
    userName: d.profiles?.full_name || 'Student Candidate',
    userEmail: d.profiles?.email || '',
    score: Number(d.score || 0),
    totalMarks: Number(d.total_marks || 0),
    accuracy: Number(d.accuracy || 0),
    correctCount: Number(d.correct_count || 0),
    wrongCount: Number(d.wrong_count || 0),
    skippedCount: Number(d.skipped_count || 0),
    timeSpentSeconds: Number(d.time_spent_seconds || 0),
    status: d.status || 'completed',
    createdAt: d.created_at,
  }));
}

export async function getTestResultsForExport(testId: string): Promise<StudentAttemptExportRow[]> {
  const rawAttempts = await getTestAttempts(testId);
  return rawAttempts.map((att, idx) => {
    const score = Number(att.score ?? 0);
    const totalMarks = Number(att.totalMarks ?? 0);
    const percentage = totalMarks > 0 ? Number(((score / totalMarks) * 100).toFixed(2)) : 0;
    const accuracy = Number(att.accuracy ?? 0);
    const seconds = Number(att.timeSpentSeconds ?? 0);
    const m = Math.floor(seconds / 60);
    const s = seconds % 60;
    return {
      rank: att.rank || idx + 1,
      candidateName: att.userName || 'Student Candidate',
      email: att.userEmail || '-',
      phone: undefined,
      score,
      totalMarks,
      percentage,
      accuracy,
      correctCount: Number(att.correctCount ?? 0),
      wrongCount: Number(att.wrongCount ?? 0),
      skippedCount: Number(att.skippedCount ?? 0),
      timeSpentMinutes: `${m}m ${s}s`,
      attemptDate: att.createdAt || new Date().toISOString(),
    };
  });
}

export function exportTestResultsToCsv(testTitle: string, rows: StudentAttemptExportRow[]): void {
  const headers = [
    'Rank',
    'Candidate Name',
    'Email / Phone',
    'Score',
    'Total Marks',
    'Percentage (%)',
    'Accuracy (%)',
    'Correct',
    'Wrong',
    'Skipped / Unattempted',
    'Time Spent (M:S)',
    'Submitted At',
  ];

  const csvLines = [headers.join(',')];
  for (const r of rows) {
    csvLines.push(
      [
        r.rank,
        r.candidateName,
        r.email || r.phone || '-',
        r.score,
        r.totalMarks,
        r.percentage,
        r.accuracy,
        r.correctCount,
        r.wrongCount,
        r.skippedCount,
        r.timeSpentMinutes,
        new Date(r.attemptDate).toLocaleString('en-IN'),
      ]
        .map(csvCell)
        .join(',')
    );
  }

  // Include UTF-8 BOM (\uFEFF) for Excel compatibility with Bengali & symbols
  const blob = new Blob(['\uFEFF' + csvLines.join('\r\n')], {
    type: 'text/csv;charset=utf-8;',
  });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  const safeTitle = testTitle.replace(/[^a-zA-Z0-9_\u0980-\u09FF]+/g, '_').slice(0, 40);
  a.download = `${safeTitle}_results_${new Date().toISOString().slice(0, 10)}.csv`;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  URL.revokeObjectURL(url);
}

export function exportTestQuestionsToCsv(testTitle: string, questions: Question[]): void {
  const headers = [
    'Question Number',
    'Question Text (English/Bengali)',
    'Option A',
    'Option B',
    'Option C',
    'Option D',
    'Correct Answer (A/B/C/D)',
    'Marks',
    'Negative Marks',
    'Difficulty',
    'Subject',
    'Chapter / Topic',
    'Diagram / Image URL',
    'Explanation / Short Notes',
  ];

  const csvLines = [headers.join(',')];
  questions.forEach((q, idx) => {
    csvLines.push(
      [
        idx + 1,
        q.questionBengaliText || q.questionText,
        q.optionA,
        q.optionB,
        q.optionC,
        q.optionD,
        q.correctOption,
        q.defaultMarks ?? 1,
        q.defaultNegativeMarks ?? 0,
        q.difficulty,
        q.subjectName || '-',
        q.chapterName || q.topicName || '-',
        q.imageUrl || '',
        q.explanationBengali || q.explanation || '',
      ]
        .map(csvCell)
        .join(',')
    );
  });

  const blob = new Blob(['\uFEFF' + csvLines.join('\r\n')], {
    type: 'text/csv;charset=utf-8;',
  });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  const safeTitle = testTitle.replace(/[^a-zA-Z0-9_\u0980-\u09FF]+/g, '_').slice(0, 40);
  a.download = `${safeTitle}_questions_${new Date().toISOString().slice(0, 10)}.csv`;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  URL.revokeObjectURL(url);
}

/** Links each test type needs before publishing (mirrors the tests_type_required_links check). */
function requiredLinkErrors(
  testType: string | null | undefined,
  examId: string | null | undefined,
  chapterId: string | null | undefined
): string[] {
  if (testType === 'topic') return chapterId ? [] : ['Topic must be selected.'];
  if (testType === 'full_mock' || testType === 'pyq')
    return examId ? [] : ['Exam must be selected.'];
  return examId || chapterId ? [] : ['Exam must be selected.'];
}

export async function validateTestForPublish(testId: string): Promise<PublishValidationResult> {
  const errors: string[] = [];

  if (!isSupabaseConfigured) {
    const test = localTests.find((t) => t.id === testId);
    if (!test) return { isValid: false, errors: ['Test not found.'] };
    errors.push(...requiredLinkErrors(test.testType, test.examId, test.chapterId));
    if (test.durationMinutes <= 0) errors.push('Test duration must be greater than 0 minutes.');
    if (test.totalMarks <= 0) errors.push('Total marks must be greater than 0.');
    const assigned = localTestQuestions.filter((tq) => tq.testId === testId);
    if (assigned.length === 0) {
      errors.push('Test must have at least one question assigned before publishing.');
    }
    return { isValid: errors.length === 0, errors };
  }

  const { data: testData, error: testError } = await supabase
    .from('tests')
    .select('*')
    .eq('id', testId)
    .maybeSingle();

  if (testError) return { isValid: false, errors: [testError.message] };
  if (!testData) return { isValid: false, errors: ['Test not found in database.'] };

  errors.push(...requiredLinkErrors(testData.test_type, testData.exam_id, testData.chapter_id));
  if (testData.duration_minutes <= 0) {
    errors.push('Test duration must be greater than 0 minutes.');
  }
  if (Number(testData.total_marks) <= 0) {
    errors.push('Total marks must be greater than 0.');
  }

  const { data: tqData, error: tqError } = await supabase
    .from('test_questions')
    .select('question_id, question_order, questions(*)')
    .eq('test_id', testId)
    .order('question_order', { ascending: true });

  if (tqError) {
    return { isValid: false, errors: [tqError.message] };
  }

  if (!tqData || tqData.length === 0) {
    errors.push('Test must have at least one question assigned before publishing.');
    return { isValid: false, errors };
  }

  // The untyped client infers the embed as an array; a to-one embed is a single object.
  (tqData as unknown as { questions: QuestionRow | null }[]).forEach((item, idx) => {
    const q = item.questions;
    if (!q) {
      errors.push(`Question #${idx + 1} data is missing from question bank.`);
    } else {
      if (!q.question_text || q.question_text.trim() === '') {
        errors.push(`Question #${idx + 1} has empty question text.`);
      }
      // An option may be a picture with no text (figure questions), so either counts.
      const row = q as unknown as Record<string, string | null | undefined>;
      const hasOption = (letter: 'a' | 'b' | 'c' | 'd') =>
        Boolean(row[`option_${letter}`]?.trim() || row[`option_${letter}_image_url`]?.trim());
      if (!hasOption('a') || !hasOption('b') || !hasOption('c') || !hasOption('d')) {
        errors.push(`Question #${idx + 1} must have all 4 options (A, B, C, D).`);
      }
      if (!['A', 'B', 'C', 'D'].includes(q.correct_option)) {
        errors.push(`Question #${idx + 1} has invalid or missing correct answer key.`);
      }
    }
  });

  return {
    isValid: errors.length === 0,
    errors,
  };
}

export async function publishTest(testId: string): Promise<{ success: boolean; error?: string }> {
  const validation = await validateTestForPublish(testId);
  if (!validation.isValid) return { success: false, error: validation.errors.join('; ') };
  try {
    await updateTest(testId, { status: 'published', isActive: true });
    return { success: true };
  } catch (err) {
    return { success: false, error: err instanceof Error ? err.message : 'Status save failed' };
  }
}

export async function archiveTest(testId: string): Promise<{ success: boolean; error?: string }> {
  try {
    await updateTest(testId, { status: 'archived', isActive: false });
    return { success: true };
  } catch (err) {
    return { success: false, error: err instanceof Error ? err.message : 'Status save failed' };
  }
}

/** Business rule for generated Topic Tests: fixed-size tests drawn from the Question Bank. */
export const TOPIC_TEST_QUESTION_COUNT = 10;

export interface GenerateTopicTestsInput {
  subjectId: string;
  chapterId: string;
  topicName: string;
  associatedExamIds?: string[];
  description?: string;
  iconUrl?: string;
  durationMinutes: number;
  passingMarks: number;
  negativeMarking: number;
  isPremium: boolean;
  questionsPerTest?: number;
}

/** Question IDs already assigned to any of the given tests, read in one paged query. */
async function getQuestionIdsUsedByTests(testIds: string[]): Promise<Set<string>> {
  const used = new Set<string>();
  if (testIds.length === 0) return used;
  if (!isSupabaseConfigured) {
    for (const id of testIds) {
      for (const a of await getTestAssignedQuestions(id)) used.add(a.questionId);
    }
    return used;
  }
  const CHUNK = 100;
  for (let i = 0; i < testIds.length; i += CHUNK) {
    const rows = await readCompleteQuery(() =>
      supabase
        .from('test_questions')
        .select('id, question_id', { count: 'exact' })
        .in('test_id', testIds.slice(i, i + CHUNK))
        .order('id', { ascending: true })
    );
    for (const r of rows as { question_id: string }[]) used.add(String(r.question_id));
  }
  return used;
}

/**
 * Splits a topic's Question Bank questions that are not yet used by any Topic Test of that
 * topic into new draft Topic Tests of `questionsPerTest` questions each (e.g. 50 -> five
 * tests of 10). Questions are referenced by ID; nothing is copied. Leftovers stay unused.
 */
export async function generateTopicTests(
  input: GenerateTopicTestsInput
): Promise<{ created: MockTest[]; eligible: number; leftover: number }> {
  const perTest = input.questionsPerTest ?? TOPIC_TEST_QUESTION_COUNT;
  if (!input.subjectId || !input.chapterId)
    throw new Error('Topic Tests must be linked to a Subject and a Topic.');

  // Only active Question Bank questions are eligible; drafts and archived ones never go
  // into generated tests.
  const [bankIds, existingTests] = await Promise.all([
    getAllAdminQuestionIds({ chapterId: input.chapterId, status: 'active' }),
    fetchAdminTests({ chapterId: input.chapterId }),
  ]);
  const topicTests = existingTests.filter(
    (t) => t.testType === 'topic' || t.testType === 'chapter_mock'
  );
  const used = await getQuestionIdsUsedByTests(topicTests.map((t) => t.id));
  // Oldest questions first so numbering follows the order they were added to the bank.
  const pool = [...bankIds].reverse().filter((id) => !used.has(id));
  const batches = Math.floor(pool.length / perTest);
  if (batches === 0)
    throw new Error(
      `Need at least ${perTest} unused questions in this topic to generate a test; found ${pool.length}.`
    );

  const created: MockTest[] = [];
  for (let i = 0; i < batches; i++) {
    const number = String(topicTests.length + i + 1).padStart(2, '0');
    const title = `${input.topicName} Test ${number}`;
    const ids = pool.slice(i * perTest, (i + 1) * perTest);
    const test = await createTest({
      title,
      slug: `${title}`
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, '-')
        .replace(/(^-|-$)/g, ''),
      description: input.description,
      iconUrl: input.iconUrl,
      testType: 'topic',
      subjectId: input.subjectId,
      chapterId: input.chapterId,
      associatedExamIds: input.associatedExamIds,
      durationMinutes: input.durationMinutes,
      totalQuestions: 0,
      totalMarks: perTest,
      passingMarks: input.passingMarks,
      negativeMarking: input.negativeMarking,
      isPremium: input.isPremium,
      orderIndex: topicTests.length + i + 1,
      isActive: false,
      status: 'draft',
    });
    const saved = await saveTestQuestions(
      test.id,
      ids.map((questionId, idx) => ({ questionId, orderIndex: idx + 1, marks: 1 }))
    );
    if (!saved.success)
      throw new Error(
        `Created ${created.length + 1} test(s), but questions for "${title}" were not saved: ${
          saved.error || 'unknown error'
        }. It is a draft with no questions; add them from Manage Questions.`
      );
    created.push({ ...test, totalQuestions: ids.length, totalMarks: ids.length });
  }
  notifyExamsUpdated();
  return { created, eligible: pool.length, leftover: pool.length - batches * perTest };
}

export const adminTestsApi = {
  generateTopicTests,
  uploadTestIcon,
  getAllAdminTests,
  getSeriesTests,
  assignTestToSeries,
  getTestById,
  createTest,
  updateTest,
  deleteTest,
  deleteArchivedTest,
  duplicateTest,
  getTestAttempts,
  getTestResultsForExport,
  exportTestResultsToCsv,
  exportTestQuestionsToCsv,
  validateTestForPublish,
  publishTest,
  archiveTest,
};
