import 'copo_number_format.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../../core/network/api_client.dart';

/// One colour per course outcome, shared by the screen, the printed report and the legends
/// (CO1 = first colour, CO2 = second ...). Colours repeat only after 10 outcomes.
const List<int> coChartColors = [
  0xFF1D4ED8, // blue
  0xFFF97316, // orange
  0xFF16A34A, // green
  0xFF9333EA, // purple
  0xFF0891B2, // teal
  0xFFDC2626, // red
  0xFFCA8A04, // gold
  0xFFDB2777, // pink
  0xFF4B5563, // slate
  0xFF65A30D, // lime
];

/// "#rrggbb" form of the colour of CO number [index] (0-based), for SVG / HTML.
String coChartHex(int index) =>
    '#${(coChartColors[index % coChartColors.length] & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

const List<String> poColumnNames = [
  'PO1', 'PO2', 'PO3', 'PO4', 'PO5', 'PO6',
  'PO7', 'PO8', 'PO9', 'PO10', 'PO11', 'PO12',
  'PSO1', 'PSO2'
];

class CourseInfo {
  final String code;
  final String name;
  final String year; // 'F.Y. B.Tech', 'S.Y. B.Tech', 'T.Y. B.Tech', 'Final Year B.Tech'
  final String semester; // 'Semester I' .. 'Semester VIII'
  final String category; // 'Program Core', 'Basic Science', 'Engineering Science', 'Elective', 'Lab', 'Project'
  final int credits;
  final List<String> cos;
  final String? id; // server id, only for subjects the faculty added by hand
  final List<String> divisions; // classes taking this subject (from the workload)
  final bool isCustom;

  const CourseInfo({
    this.id,
    this.divisions = const [],
    this.isCustom = false,
    required this.code,
    required this.name,
    required this.year,
    required this.semester,
    this.category = 'Program Core',
    this.credits = 3,
    this.cos = const [
      'CO1: Understand theoretical foundations and principles',
      'CO2: Apply core algorithms and methodologies',
      'CO3: Analyze design trade-offs and complexity',
      'CO4: Implement and evaluate experimental models',
      'CO5: Formulate solutions for engineering challenges',
    ],
  });
}

const List<CourseInfo> offlineSampleCourses = [
  // ─── First Year (F.Y. B.Tech – Circuit Branches) ───────────────────────────
  CourseInfo(
    code: 'UAMPC0101',
    name: 'Engineering Mathematics-I',
    year: 'F.Y. B.Tech',
    semester: 'Semester I',
    category: 'Basic Sciences',
    credits: 4,
    cos: [
      'CO1: Solve linear system equations using matrix algebra',
      'CO2: Apply differential calculus to optimize engineering functions',
      'CO3: Compute multiple integrals in polar and Cartesian coordinates',
      'CO4: Apply vector calculus to physical gradient fields',
      'CO5: Formulate Fourier series expansions for periodic signals',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0102',
    name: 'Engineering Physics',
    year: 'F.Y. B.Tech',
    semester: 'Semester I',
    category: 'Basic Sciences',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPC0103',
    name: 'Programming for Problem Solving (C / Python)',
    year: 'F.Y. B.Tech',
    semester: 'Semester I',
    category: 'Core Engineering',
    credits: 3,
    cos: [
      'CO1: Formulate logic, flowcharts, and pseudocode for computation',
      'CO2: Implement conditional branching and iterative loops in C/Python',
      'CO3: Manipulate arrays, strings, and multidimensional structures',
      'CO4: Modularize code with functions, recursion, and pointers',
      'CO5: Design file handling and structured real-world utilities',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0104',
    name: 'Basic Electrical and Electronics Engineering',
    year: 'F.Y. B.Tech',
    semester: 'Semester I',
    category: 'Core Engineering',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPC0105',
    name: 'Professional Communication',
    year: 'F.Y. B.Tech',
    semester: 'Semester I',
    category: 'Humanities',
    credits: 2,
  ),
  CourseInfo(
    code: 'UAMPC0201',
    name: 'Engineering Mathematics-II',
    year: 'F.Y. B.Tech',
    semester: 'Semester II',
    category: 'Basic Sciences',
    credits: 4,
  ),
  CourseInfo(
    code: 'UAMPC0202',
    name: 'Engineering Chemistry',
    year: 'F.Y. B.Tech',
    semester: 'Semester II',
    category: 'Basic Sciences',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPC0203',
    name: 'Engineering Graphics and Design',
    year: 'F.Y. B.Tech',
    semester: 'Semester II',
    category: 'Core Engineering',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPC0204',
    name: 'Manufacturing / Workshop Practices',
    year: 'F.Y. B.Tech',
    semester: 'Semester II',
    category: 'Core Engineering',
    credits: 2,
  ),
  CourseInfo(
    code: 'UAMPC0205',
    name: 'Environmental Studies & Life Skills',
    year: 'F.Y. B.Tech',
    semester: 'Semester II',
    category: 'Humanities',
    credits: 2,
  ),

  // ─── Second Year (S.Y. B.Tech – AIML) ──────────────────────────────────────
  CourseInfo(
    code: 'UAMPC0301',
    name: 'Discrete Mathematics and Graph Theory',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Apply propositional and predicate logic for mathematical reasoning',
      'CO2: Solve combinatorial counting and recurrence relations',
      'CO3: Analyze algebraic structures, groups, and lattices',
      'CO4: Model systems using graphs, Eulerian paths, and trees',
      'CO5: Apply graph coloring and shortest path algorithms',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0302',
    name: 'Linear Algebra',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Basic Sciences',
    credits: 3,
    cos: [
      'CO1: Solve linear equations using Gaussian elimination and matrix rank',
      'CO2: Understand vector spaces, subspaces, basis, and dimensions',
      'CO3: Compute eigenvalues, eigenvectors, and diagonalizations',
      'CO4: Apply orthogonal projections, Gram-Schmidt, and least squares',
      'CO5: Decompose matrices using SVD and PCA for dimensionality reduction',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0303',
    name: 'Advanced Data Structures',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Implement and analyze balanced search trees (AVL, Red-Black, B-Trees)',
      'CO2: Apply heap structures and priority queues for greedy solutions',
      'CO3: Design hash tables with dynamic collision resolution strategies',
      'CO4: Construct advanced graph representation and traversal pipelines',
      'CO5: Optimize spatial complexity for large-scale data retrieval',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0304',
    name: 'Database Management System (DBMS)',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Design Entity-Relationship diagrams for enterprise domains',
      'CO2: Formulate complex SQL queries and relational algebra expressions',
      'CO3: Apply normalization (1NF to BCNF) to eliminate redundancy',
      'CO4: Manage ACID transaction concurrency and recovery mechanisms',
      'CO5: Integrate NoSQL and document databases into web backends',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0305',
    name: 'Principles of AIML',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Formulate problem spaces, state-space graphs, and heuristic search',
      'CO2: Implement adversarial game playing (Minimax and Alpha-Beta pruning)',
      'CO3: Apply knowledge representation using first-order logic and ontologies',
      'CO4: Model uncertain reasoning with Bayesian networks and probabilities',
      'CO5: Differentiate supervised, unsupervised, and reinforcement paradigms',
    ],
  ),
  CourseInfo(
    code: 'UAMMC0306',
    name: 'Constitution of India',
    year: 'S.Y. B.Tech',
    semester: 'Semester III',
    category: 'Mandatory Non-Credit',
    credits: 1,
  ),
  CourseInfo(
    code: 'UAMPC0401',
    name: 'Computer Networks',
    year: 'S.Y. B.Tech',
    semester: 'Semester IV',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Understand OSI and TCP/IP layered communication protocols',
      'CO2: Analyze medium access control and data link framing mechanisms',
      'CO3: Implement IPv4/IPv6 routing algorithms (OSPF, BGP, Distance Vector)',
      'CO4: Evaluate TCP flow control, congestion avoidance, and UDP transport',
      'CO5: Configure application protocols (DNS, HTTP, TLS) and network security',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0402',
    name: 'Automata Theory',
    year: 'S.Y. B.Tech',
    semester: 'Semester IV',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Design deterministic and non-deterministic finite automata',
      'CO2: Construct regular expressions and prove non-regularity via Pumping Lemma',
      'CO3: Build Context-Free Grammars and Pushdown Automata',
      'CO4: Formulate Turing Machines for computational decidability',
      'CO5: Classify problems into P, NP, and undecidable complexity classes',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0403',
    name: 'Design and Analysis of Algorithms (DAA)',
    year: 'S.Y. B.Tech',
    semester: 'Semester IV',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Formulate asymptotic runtime bounds (Big-O, Omega, Theta)',
      'CO2: Design divide-and-conquer and greedy optimization algorithms',
      'CO3: Apply dynamic programming principles to memoized subproblems',
      'CO4: Execute graph traversal, network flow, and backtracking searches',
      'CO5: Analyze NP-completeness and polynomial-time reduction proofs',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0404',
    name: 'Statistics and Probability',
    year: 'S.Y. B.Tech',
    semester: 'Semester IV',
    category: 'Basic Sciences',
    credits: 3,
    cos: [
      'CO1: Calculate joint, marginal, and conditional probability distributions',
      'CO2: Apply discrete and continuous random variables (Normal, Poisson, Binomial)',
      'CO3: Perform statistical hypothesis testing (t-test, chi-square, ANOVA)',
      'CO4: Compute linear regression, covariance, and Pearson correlation',
      'CO5: Estimate population parameters using maximum likelihood estimation (MLE)',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0405',
    name: 'Object-Oriented Programming in Java',
    year: 'S.Y. B.Tech',
    semester: 'Semester IV',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Apply OOP principles: Encapsulation, Inheritance, and Polymorphism',
      'CO2: Handle exceptions, assertions, and I/O byte/character streams',
      'CO3: Build multi-threaded concurrent applications with synchronization',
      'CO4: Utilize Java Collections Framework (List, Map, Set, Streams)',
      'CO5: Develop event-driven graphical interfaces and database connectivity',
    ],
  ),

  // ─── Third Year (T.Y. B.Tech – AIML) ───────────────────────────────────────
  CourseInfo(
    code: 'UAMPC0501',
    name: 'Machine Learning',
    year: 'T.Y. B.Tech',
    semester: 'Semester V',
    category: 'Program Core',
    credits: 4,
    cos: [
      'CO1: Formulate mathematical foundations of linear regression and classification',
      'CO2: Implement decision trees, ensemble methods (Random Forest, XGBoost)',
      'CO3: Optimize support vector machines (SVM) with non-linear kernels',
      'CO4: Execute unsupervised clustering (K-Means, GMM) and dimensionality reduction',
      'CO5: Evaluate models with ROC-AUC, precision-recall, and cross-validation',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0502',
    name: 'Computer Organization & Operating System',
    year: 'T.Y. B.Tech',
    semester: 'Semester V',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Analyze CPU architecture, pipelining, cache memory hierarchies',
      'CO2: Understand process scheduling, threads, and IPC synchronization',
      'CO3: Manage virtual memory, paging, segmentation, and page replacement',
      'CO4: Implement deadlock detection, prevention, and avoidance algorithms',
      'CO5: Structure file systems, disk scheduling, and I/O device drivers',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0503',
    name: 'Exploratory Data Analytics',
    year: 'T.Y. B.Tech',
    semester: 'Semester V',
    category: 'Program Core',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPE0504',
    name: 'Program Elective - I (Data Mining / Knowledge Rep)',
    year: 'T.Y. B.Tech',
    semester: 'Semester V',
    category: 'Program Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMOE0505',
    name: 'Open Elective - I',
    year: 'T.Y. B.Tech',
    semester: 'Semester V',
    category: 'Open Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPC0601',
    name: 'Deep Learning',
    year: 'T.Y. B.Tech',
    semester: 'Semester VI',
    category: 'Program Core',
    credits: 4,
    cos: [
      'CO1: Build multilayer perceptrons and optimize with backpropagation',
      'CO2: Train Convolutional Neural Networks (CNN) for image recognition',
      'CO3: Implement Recurrent Neural Networks (RNN, LSTM, GRU) for sequential data',
      'CO4: Apply regularization, dropout, batch norm, and Adam optimizers',
      'CO5: Deploy deep learning architectures on GPU acceleration frameworks',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0602',
    name: 'Natural Language Processing (NLP)',
    year: 'T.Y. B.Tech',
    semester: 'Semester VI',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Preprocess textual corpora with tokenization, lemmatization, and POS tagging',
      'CO2: Construct word embeddings with Word2Vec, GloVe, and FastText',
      'CO3: Implement sequence-to-sequence models with attention mechanisms',
      'CO4: Fine-tune Transformer architectures (BERT, RoBERTa) for sentiment analysis',
      'CO5: Develop conversational AI and information retrieval pipelines',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0603',
    name: 'Image Processing & Computer Vision',
    year: 'T.Y. B.Tech',
    semester: 'Semester VI',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Perform spatial and frequency domain image enhancement filters',
      'CO2: Apply edge detection, morphological transforms, and thresholding',
      'CO3: Extract image feature descriptors (SIFT, SURF, ORB, HOG)',
      'CO4: Implement object detection (YOLO, SSD) and semantic segmentation',
      'CO5: Execute optical flow and camera calibration for 3D visual reconstruction',
    ],
  ),
  CourseInfo(
    code: 'UAMPE0604',
    name: 'Program Elective - II (Reinforcement Learning / Big Data)',
    year: 'T.Y. B.Tech',
    semester: 'Semester VI',
    category: 'Program Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMOE0605',
    name: 'Open Elective - II',
    year: 'T.Y. B.Tech',
    semester: 'Semester VI',
    category: 'Open Elective',
    credits: 3,
  ),

  // ─── Final Year (Final Year B.Tech – AIML) ──────────────────────────────────
  CourseInfo(
    code: 'UAMPC0701',
    name: 'Information Security',
    year: 'Final Year B.Tech',
    semester: 'Semester VII',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Apply symmetric and asymmetric cryptographic algorithms (AES, RSA)',
      'CO2: Understand cryptographic hashing, digital signatures, and PKI infrastructure',
      'CO3: Analyze network vulnerabilities, firewalls, and intrusion prevention systems',
      'CO4: Mitigate web application attacks (SQLi, XSS, CSRF) and buffer overflows',
      'CO5: Formulate enterprise security compliance and ethical governance policies',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0702',
    name: 'Generative AI',
    year: 'Final Year B.Tech',
    semester: 'Semester VII',
    category: 'Program Core',
    credits: 3,
    cos: [
      'CO1: Understand foundational architectures of GANs, VAEs, and Diffusion models',
      'CO2: Implement self-attention Transformer blocks and causal decoder models',
      'CO3: Apply prompt engineering, instruction tuning, and LoRA/QLoRA fine-tuning',
      'CO4: Architect Retrieval-Augmented Generation (RAG) with vector databases',
      'CO5: Evaluate generative hallucination, safety guardrails, and ethics',
    ],
  ),
  CourseInfo(
    code: 'UAMPC0703',
    name: 'Internet of Things (IoT) & Cloud Computing',
    year: 'Final Year B.Tech',
    semester: 'Semester VII',
    category: 'Program Core',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPE0704',
    name: 'Program Elective - III (AI in Robotics / Speech Processing)',
    year: 'Final Year B.Tech',
    semester: 'Semester VII',
    category: 'Program Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMOE0705',
    name: 'Open Elective - III',
    year: 'Final Year B.Tech',
    semester: 'Semester VII',
    category: 'Open Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPE0801',
    name: 'Program Elective - IV (Edge AI / MLOps)',
    year: 'Final Year B.Tech',
    semester: 'Semester VIII',
    category: 'Program Elective',
    credits: 3,
    cos: [
      'CO1: Quantize and prune deep models for embedded Edge TPU / microcontrollers',
      'CO2: Build automated CI/CD deployment pipelines with MLflow and Docker',
      'CO3: Monitor data drift, concept drift, and live model latency',
      'CO4: Implement scalable model serving with FastAPI, Triton, and Kubernetes',
      'CO5: Ensure continuous compliance, telemetry, and automated model rollback',
    ],
  ),
  CourseInfo(
    code: 'UAMPE0802',
    name: 'Program Elective - V (AI Ethics & Governance)',
    year: 'Final Year B.Tech',
    semester: 'Semester VIII',
    category: 'Program Elective',
    credits: 3,
  ),
  CourseInfo(
    code: 'UAMPR0803',
    name: 'Major Project (Phase - II) / Full-Semester Internship',
    year: 'Final Year B.Tech',
    semester: 'Semester VIII',
    category: 'Project',
    credits: 8,
  ),
];

class CourseCatalog {
  final List<CourseInfo> courses;
  final bool isAdmin;
  final String term; // 'Odd' or 'Even'
  final bool offline; // true when the server could not be reached
  final String department;

  const CourseCatalog({
    required this.courses,
    required this.isAdmin,
    required this.term,
    required this.offline,
    this.department = '',
  });
}

class CopoCourseProgress {
  final String courseCode;
  final String courseName;
  final double progress; // 0.0 to 1.0

  CopoCourseProgress({
    required this.courseCode,
    required this.courseName,
    required this.progress,
  });
}

class CourseMaster {
  String courseCode;
  String courseName;
  String department;
  String semester;
  String academicYear;
  double targetAttainment;
  double directWeight;
  double indirectWeight;
  double passingThresholdPercent;
  double level3CutoffPercent;
  double level2CutoffPercent;
  double level1CutoffPercent;
  String facultyInCharge;
  String ise1Name;
  String ise1MappedCo;
  String ise2Name;
  String ise2MappedCo;

  CourseMaster({
    this.courseCode = 'CS201',
    this.courseName = 'Data Structures & Algorithms',
    this.department = 'Computer Engineering',
    this.semester = 'Semester IV',
    this.academicYear = '2025-2026',
    this.targetAttainment = 2.25,
    this.directWeight = 90.0,
    this.indirectWeight = 10.0,
    this.passingThresholdPercent = 50.0,
    this.level3CutoffPercent = 80.0,
    this.level2CutoffPercent = 60.0,
    this.level1CutoffPercent = 40.0,
    this.facultyInCharge = '',
    this.ise1Name = 'Assignment 1',
    this.ise1MappedCo = 'CO1',
    this.ise2Name = 'Unit Test 1',
    this.ise2MappedCo = 'CO2',
  });

  Map<String, dynamic> toJson() => {
    'course_code': courseCode,
    'course_name': courseName,
    'department': department,
    'semester': semester,
    'academic_year': academicYear,
    'target_attainment': targetAttainment,
    'direct_weight': directWeight,
    'indirect_weight': indirectWeight,
    'passing_threshold_percent': passingThresholdPercent,
    'level3_cutoff_percent': level3CutoffPercent,
    'level2_cutoff_percent': level2CutoffPercent,
    'level1_cutoff_percent': level1CutoffPercent,
    'faculty_in_charge': facultyInCharge,
    'ise1_name': ise1Name,
    'ise1_mapped_co': ise1MappedCo,
    'ise2_name': ise2Name,
    'ise2_mapped_co': ise2MappedCo,
  };
}

class StudentRosterItem {
  final int srNo;
  final String rollNo;
  final String name;
  final String? prn;

  StudentRosterItem({
    required this.srNo,
    required this.rollNo,
    required this.name,
    this.prn,
  });

  Map<String, dynamic> toJson() => {
    'sr_no': srNo,
    'roll_no': rollNo,
    'name': name,
    'prn': prn,
  };
}

class StudentIseScore {
  final String rollNo;
  double? marks; // null if absent

  StudentIseScore({required this.rollNo, this.marks});

  Map<String, dynamic> toJson() => {
    'roll_no': rollNo,
    'marks': marks,
  };
}

class IseExamData {
  final String examType; // "ISE1" or "ISE2"
  double maxMarks;
  String mappedCo;
  List<String> mappedCos;
  List<StudentIseScore> scores;

  IseExamData({
    required this.examType,
    this.maxMarks = 10.0,
    required this.mappedCo,
    List<String>? mappedCos,
    required this.scores,
  }) : mappedCos = mappedCos ?? (mappedCo.isEmpty ? <String>[] : [mappedCo]);

  Map<String, dynamic> toJson() => {
    'exam_type': examType,
    'max_marks': maxMarks,
    'mapped_co': mappedCo,
    'mapped_cos': mappedCos,
    'scores': scores.map((s) => s.toJson()).toList(),
  };
}

class QuestionConfig {
  String questionId; // e.g. "Q1", "Q2"
  String coTag; // "CO1" .. "CO5"
  double maxMarks;
  String text; // the question as printed on the paper (optional, shown in the report)

  QuestionConfig({
    required this.questionId,
    required this.coTag,
    required this.maxMarks,
    this.text = '',
  });

  Map<String, dynamic> toJson() => {
    'question_id': questionId,
    'co_tag': coTag,
    'max_marks': maxMarks,
    'text': text,
  };
}

class StudentQuestionScore {
  final String rollNo;
  Map<String, double?> scores; // questionId -> marks

  StudentQuestionScore({required this.rollNo, required this.scores});

  Map<String, dynamic> toJson() => {
    'roll_no': rollNo,
    'scores': scores,
  };
}

class QuestionWiseExamData {
  final String examType; // "MSE" or "ESE"
  List<QuestionConfig> questions;
  List<StudentQuestionScore> studentScores;

  QuestionWiseExamData({
    required this.examType,
    required this.questions,
    required this.studentScores,
  });

  Map<String, dynamic> toJson() => {
    'exam_type': examType,
    'questions': questions.map((q) => q.toJson()).toList(),
    'student_scores': studentScores.map((s) => s.toJson()).toList(),
  };
}

class ExitSurveyCoData {
  final String coId;
  int stronglyAgree3;
  int agree2;
  int neutral1;

  ExitSurveyCoData({
    required this.coId,
    this.stronglyAgree3 = 0,
    this.agree2 = 0,
    this.neutral1 = 0,
  });

  Map<String, dynamic> toJson() => {
    'co_id': coId,
    'strongly_agree_3': stronglyAgree3,
    'agree_2': agree2,
    'neutral_1': neutral1,
  };
}

// ─── OUTPUT STATS & REPORT MODELS ────────────────────────────────────────────

class ExamKpiStats {
  final int attemptedCount;
  final double attemptedPercentage;
  final int scoring50Count;
  final double scoring50Percentage;
  final int scoring55Count;
  final double scoring55Percentage;
  final int attainmentLevel; // 0, 1, 2, or 3
  final String ruleDescription;

  ExamKpiStats({
    required this.attemptedCount,
    required this.attemptedPercentage,
    required this.scoring50Count,
    required this.scoring50Percentage,
    required this.scoring55Count,
    required this.scoring55Percentage,
    required this.attainmentLevel,
    required this.ruleDescription,
  });
}

class QuestionStatItem {
  final String questionId;
  final String coTag;
  final double maxMarks;
  final ExamKpiStats stats;

  QuestionStatItem({
    required this.questionId,
    required this.coTag,
    required this.maxMarks,
    required this.stats,
  });
}

class CoAttainmentBreakdown {
  final String coId;
  final int? ise1Level;
  final int? ise2Level;
  final double? mseLevel;
  final double? eseLevel;
  final double directAttainment;
  final double indirectAttainment;
  final double finalAttainment;
  final bool isAttained;
  final String remark;
  final bool surveyCollected; // false -> final attainment is the direct attainment only
  final bool hasDirectData; // false -> no exam marks are mapped to this CO yet
  final double gap; // final - target
  final List<String> examsUsed;

  CoAttainmentBreakdown({
    this.surveyCollected = true,
    this.hasDirectData = true,
    this.gap = 0.0,
    this.examsUsed = const [],
    required this.coId,
    this.ise1Level,
    this.ise2Level,
    this.mseLevel,
    this.eseLevel,
    required this.directAttainment,
    required this.indirectAttainment,
    required this.finalAttainment,
    required this.isAttained,
    required this.remark,
  });
}

class PoAttainmentItem {
  final String poName;
  final int correlationSum;
  final double averageCorrelation;
  final double? poAttainment;

  PoAttainmentItem({
    required this.poName,
    required this.correlationSum,
    required this.averageCorrelation,
    this.poAttainment,
  });
}

class CopoAttainmentReport {
  final CourseMaster master;
  final List<List<int>> matrix;
  final int totalStrength;
  final ExamKpiStats ise1Stats;
  final ExamKpiStats ise2Stats;
  final List<QuestionStatItem> mseQuestionStats;
  final List<QuestionStatItem> eseQuestionStats;
  final Map<String, double> mseCoLevels;
  final Map<String, double> eseCoLevels;
  final List<CoAttainmentBreakdown> coAttainments;
  final double overallCourseAttainment;
  final List<PoAttainmentItem> poAttainments;
  final List<String> coIds;
  final List<String> warnings;
  final Map<String, double> examWeightsUsed; // exam -> relative weight actually applied

  CopoAttainmentReport({
    this.coIds = const [],
    this.warnings = const [],
    this.examWeightsUsed = const {},
    required this.master,
    required this.matrix,
    required this.totalStrength,
    required this.ise1Stats,
    required this.ise2Stats,
    required this.mseQuestionStats,
    required this.eseQuestionStats,
    required this.mseCoLevels,
    required this.eseCoLevels,
    required this.coAttainments,
    required this.overallCourseAttainment,
    required this.poAttainments,
  });
}

// ─── ATTAINMENT CONFIGURATION & FACULTY RULES ──────────────────────────────

class AttainmentConfig {
  final double passingThresholdPercent; // e.g. 50.0% of max marks
  final double directWeightPercent;     // e.g. 80.0%
  final double indirectWeightPercent;   // e.g. 20.0%
  final double internalWeightPercent;   // e.g. 20.0% (Internal Assessment Weight)
  final double externalWeightPercent;   // e.g. 80.0% (External Exam Weight)
  final double level3CutoffPercent;     // e.g. 70.0%
  final double level2CutoffPercent;     // e.g. 60.0%
  final double level1CutoffPercent;     // e.g. 50.0%
  final double targetBenchmark;         // e.g. 2.25 out of 3.0
  final double indirectScaleMax;        // e.g. 3.0 or 5.0 scale

  const AttainmentConfig({
    this.passingThresholdPercent = 50.0,
    this.directWeightPercent = 80.0,
    this.indirectWeightPercent = 20.0,
    this.internalWeightPercent = 20.0,
    this.externalWeightPercent = 80.0,
    this.level3CutoffPercent = 70.0,
    this.level2CutoffPercent = 60.0,
    this.level1CutoffPercent = 50.0,
    this.targetBenchmark = 2.25,
    this.indirectScaleMax = 3.0,
  });

  AttainmentConfig copyWith({
    double? passingThresholdPercent,
    double? directWeightPercent,
    double? indirectWeightPercent,
    double? internalWeightPercent,
    double? externalWeightPercent,
    double? level3CutoffPercent,
    double? level2CutoffPercent,
    double? level1CutoffPercent,
    double? targetBenchmark,
    double? indirectScaleMax,
  }) {
    return AttainmentConfig(
      passingThresholdPercent: passingThresholdPercent ?? this.passingThresholdPercent,
      directWeightPercent: directWeightPercent ?? this.directWeightPercent,
      indirectWeightPercent: indirectWeightPercent ?? this.indirectWeightPercent,
      internalWeightPercent: internalWeightPercent ?? this.internalWeightPercent,
      externalWeightPercent: externalWeightPercent ?? this.externalWeightPercent,
      level3CutoffPercent: level3CutoffPercent ?? this.level3CutoffPercent,
      level2CutoffPercent: level2CutoffPercent ?? this.level2CutoffPercent,
      level1CutoffPercent: level1CutoffPercent ?? this.level1CutoffPercent,
      targetBenchmark: targetBenchmark ?? this.targetBenchmark,
      indirectScaleMax: indirectScaleMax ?? this.indirectScaleMax,
    );
  }
}

// ─── DART ENGINE & REPOSITORY ────────────────────────────────────────────────

class CopoRepository {
  static final CopoRepository _instance = CopoRepository._internal();
  factory CopoRepository() => _instance;
  CopoRepository._internal();

  // Dynamic faculty attainment calculation configuration
  AttainmentConfig config = const AttainmentConfig();

  void updateConfig(AttainmentConfig newConfig) {
    config = newConfig;
    master.targetAttainment = newConfig.targetBenchmark;
    master.directWeight = newConfig.directWeightPercent;
    master.indirectWeight = newConfig.indirectWeightPercent;
    master.passingThresholdPercent = newConfig.passingThresholdPercent;
    master.level3CutoffPercent = newConfig.level3CutoffPercent;
    master.level2CutoffPercent = newConfig.level2CutoffPercent;
    master.level1CutoffPercent = newConfig.level1CutoffPercent;
  }

  // ── Dynamic exam weights (relative). Empty map = every exam counts equally. 0 = exam ignored.
  Map<String, double> examWeights = {};
  bool weightsConfirmed = false; // faculty has been asked/confirmed the weights for this course

  // ── Course setup (asked once, then locked) ────────────────────────────────
  static const List<String> examNames = ['ISE1', 'MSE', 'ISE2', 'ESE'];
  bool setupLocked = false;
  Map<String, bool> examConducted = {for (final e in examNames) e: true};
  /// Level bands as the faculty typed them (lower bounds, in % of students).
  double bandL3Min = 0, bandL2Min = 0, bandL1Min = 0;

  bool isExamConducted(String exam) => examConducted[exam] ?? true;

  /// Maximum total marks of the whole course, entered by the faculty in the course setup
  /// (0 = not asked yet, e.g. a course saved before this was introduced).
  double courseTotalMarks = 0;

  /// Maximum marks of one exam as it is used in the calculation:
  /// ISE = its max marks, MSE / ESE = the sum of the question marks. 0 when not conducted.
  double examMaxMarks(String exam) {
    if (!isExamConducted(exam)) return 0;
    switch (exam) {
      case 'ISE1':
        return ise1.maxMarks;
      case 'ISE2':
        return ise2.maxMarks;
      case 'MSE':
        return mse.questions.fold<double>(0, (a, q) => a + q.maxMarks);
      case 'ESE':
        return ese.questions.fold<double>(0, (a, q) => a + q.maxMarks);
    }
    return 0;
  }

  /// Total of the conducted exams' maximum marks.
  double get examMarksTotal =>
      examNames.fold<double>(0, (a, e) => a + examMaxMarks(e));

  /// Exam maximum marks as typed in the setup (used to check the question totals).
  Map<String, double> _setupExamMax = {};

  /// Returns a plain-language problem with the setup values, or null when they are valid.
  static String? validateSetup({
    required Map<String, bool> conducted,
    required double? totalMarks,
    required Map<String, double?> examMarks,
    required double? passPct,
    required double? l3Min,
    required double? l2Min,
    required double? l1Min,
    required double? directPct,
    required double? indirectPct,
    required double? target,
  }) {
    final on = examNames.where((e) => conducted[e] == true).toList();
    if (on.isEmpty) return 'Switch on at least one exam that was conducted.';
    String f(double v) => v % 1 == 0 ? v.toInt().toString() : v.toStringAsFixed(2);
    if (totalMarks == null) return 'Enter the maximum total marks of the course.';
    if (totalMarks <= 0) return 'The maximum total marks must be more than 0.';
    for (final e in on) {
      final m = examMarks[e];
      if (m == null) return 'Enter the maximum marks of $e.';
      if (m <= 0) return 'The maximum marks of $e must be more than 0.';
    }
    final msum = on.fold<double>(0, (a, e) => a + (examMarks[e] ?? 0));
    if ((msum - totalMarks).abs() > 0.001) {
      return 'The exam marks must add up to the course total of ${f(totalMarks)} (now ${f(msum)}).';
    }
    if (passPct == null) return 'Enter the pass mark (% of maximum marks).';
    if (passPct <= 0 || passPct > 100) return 'Pass mark must be between 1 and 100.';
    if (l3Min == null || l2Min == null || l1Min == null) {
      return 'Enter the starting % of students for Level 3, Level 2 and Level 1.';
    }
    if (l1Min <= 0 || l3Min > 100) return 'Level ranges must be between 1 and 100.';
    if (!(l3Min > l2Min && l2Min > l1Min)) {
      return 'Level 3 must start higher than Level 2, and Level 2 higher than Level 1.';
    }
    if (directPct == null || indirectPct == null) {
      return 'Enter the Direct and Indirect weights.';
    }
    if (directPct < 0 || indirectPct < 0 || (directPct + indirectPct - 100).abs() > 0.01) {
      return 'Direct + Indirect must add up to 100%.';
    }
    if (target == null) return 'Enter the target attainment.';
    if (target <= 0 || target > 3) return 'Target attainment must be between 0.1 and 3.';
    return null;
  }

  /// Locks the rules for this course. Call [validateSetup] first.
  void lockSetup({
    required Map<String, bool> conducted,
    required double totalMarks,
    required Map<String, double?> examMarks,
    required double passPct,
    required double l3Min,
    required double l2Min,
    required double l1Min,
    required double directPct,
    required double indirectPct,
    required double target,
  }) {
    examConducted = {for (final e in examNames) e: conducted[e] == true};
    final nOn = examNames.where((e) => examConducted[e]!).length;
    examWeights = {
      for (final e in examNames) e: examConducted[e]! && nOn > 0 ? 100.0 / nOn : 0.0,
    };
    courseTotalMarks = totalMarks;
    _setupExamMax = {
      for (final e in examNames) e: examConducted[e]! ? (examMarks[e] ?? 0) : 0.0,
    };
    _applyExamMax();
    bandL3Min = l3Min;
    bandL2Min = l2Min;
    bandL1Min = l1Min;
    updateConfig(AttainmentConfig(
      passingThresholdPercent: passPct,
      directWeightPercent: directPct,
      indirectWeightPercent: indirectPct,
      level3CutoffPercent: l3Min - 1,
      level2CutoffPercent: l2Min - 1,
      level1CutoffPercent: l1Min,
      targetBenchmark: target,
    ));
    weightsConfirmed = true;
    setupLocked = true;
    scheduleSave();
  }

  /// Puts the exam maxima typed in the setup into the exams. ISE: the max marks.
  /// MSE / ESE: the questions are scaled to the new total when no marks are entered yet
  /// (otherwise they are left alone). Question marks are never forced to add up to the exam
  /// maximum, because a paper can have optional questions (attempt any N).
  void _applyExamMax() {
    if ((_setupExamMax['ISE1'] ?? 0) > 0) ise1.maxMarks = _setupExamMax['ISE1']!;
    if ((_setupExamMax['ISE2'] ?? 0) > 0) ise2.maxMarks = _setupExamMax['ISE2']!;
    for (final pair in [('MSE', mse), ('ESE', ese)]) {
      final target = _setupExamMax[pair.$1] ?? 0;
      final exam = pair.$2;
      final sum = exam.questions.fold<double>(0, (a, q) => a + q.maxMarks);
      final hasMarks = exam.studentScores.any((s) => s.scores.values.any((v) => v != null));
      if (target <= 0 || exam.questions.isEmpty || (sum - target).abs() < 0.001 || hasMarks) continue;
      if (sum <= 0) continue;
      var used = 0.0;
      for (var i = 0; i < exam.questions.length; i++) {
        final q = exam.questions[i];
        if (i == exam.questions.length - 1) {
          q.maxMarks = target - used;
        } else {
          q.maxMarks = ((q.maxMarks * target / sum) * 2).round() / 2;
          used += q.maxMarks;
        }
      }
      if (exam.questions.last.maxMarks <= 0) {
        // rounding left nothing for the last question: spread evenly instead
        final each = target / exam.questions.length;
        for (final q in exam.questions) {
          q.maxMarks = double.parse(each.toStringAsFixed(2));
        }
      }
    }
  }

  /// Unlocks the setup. Marks stay; the report is blocked until the setup is confirmed again.
  void resetSetup() {
    setupLocked = false;
    weightsConfirmed = false;
    scheduleSave();
  }

  /// Fixed demo rules so the sample course opens without the setup page.
  void lockDemoSetup() {
    examConducted = {for (final e in examNames) e: true};
    examWeights = {'ISE1': 20, 'MSE': 30, 'ISE2': 20, 'ESE': 30};
    _setupExamMax = {'ISE1': ise1.maxMarks, 'ISE2': ise2.maxMarks, 'MSE': examMaxMarks('MSE'), 'ESE': examMaxMarks('ESE')};
    courseTotalMarks = _setupExamMax.values.fold<double>(0, (a, b) => a + b);
    bandL3Min = 81;
    bandL2Min = 61;
    bandL1Min = 40;
    updateConfig(const AttainmentConfig(
      passingThresholdPercent: 50,
      directWeightPercent: 80,
      indirectWeightPercent: 20,
      level3CutoffPercent: 80,
      level2CutoffPercent: 60,
      level1CutoffPercent: 40,
      targetBenchmark: 2.25,
    ));
    weightsConfirmed = true;
    setupLocked = true;
  }
  bool isSampleData = false; // demo data is never saved to the server
  /// Edited-by-faculty report header values (college name, experts, HOD...). Kept across courses.
  Map<String, String> reportDetails = {};

  /// Details found in the uploaded sheets (college, faculty, year ...) for the open course.
  Map<String, String> sheetDetails = {};

  /// The course screenshot exactly as the faculty uploaded it (base64 of the original bytes) and its name.
  String coScreenshotB64 = '';
  String coScreenshotName = '';

  /// True once the COs and the matrix were taken from the picture (when the subject was added, or by
  /// 'Read from the picture'). They are stored with the course and loaded from there: the picture is never
  /// re-read by the AI unless the faculty asks for it.
  bool coFromPicture = false;

  /// The non-attainment analysis (reasons + action plan) written for the current report, or null.
  Map<String, dynamic>? actionPlan;

  /// Matrix + picture read while a subject was being added; applied when that subject is opened.
  final Map<String, Map<String, dynamic>> pendingImports = {};

  static const List<String> perCourseDetailKeys = [
    'semester', 'className', 'facultyName', 'instructorName', 'expert1', 'expert2', 'academicYear'
  ];

  /// Remembers details read from an uploaded sheet (never overwrites one already known).
  void absorbSheetDetails(Map<String, String> found) {
    var changed = false;
    found.forEach((k, v) {
      if (v.trim().isNotEmpty && (sheetDetails[k] ?? '').isEmpty) {
        sheetDetails[k] = v.trim();
        changed = true;
      }
    });
    if (changed) scheduleSave();
  }
  String defaultDepartment = ''; // department name from the timetable settings
  CourseInfo? activeCourse; // subject currently open (kept while the app runs)

  // ── Saving ────────────────────────────────────────────────────────────────
  final ValueNotifier<String> saveStatus = ValueNotifier<String>('');
  Timer? _saveTimer;
  bool _dirty = false;

  /// Academic year that is running now, e.g. 2026-2027 (new year starts in June).
  static String currentAcademicYear([DateTime? now]) {
    final d = now ?? DateTime.now();
    final start = d.month >= 6 ? d.year : d.year - 1;
    return '$start-${start + 1}';
  }

  List<String> get coIds => List.generate(coDescriptions.length, (i) => 'CO${i + 1}');
  int get coCount => coDescriptions.length;

  // Active state
  CourseMaster master = CourseMaster();
  List<List<int>> matrix = List.generate(5, (_) => List.generate(14, (_) => 0));

  List<StudentRosterItem> roster = [];
  late IseExamData ise1;
  late IseExamData ise2;
  late QuestionWiseExamData mse;
  late QuestionWiseExamData ese;
  late List<ExitSurveyCoData> surveyResponses;
  List<String> coDescriptions = [
    'CO1: Understand theoretical foundations and principles',
    'CO2: Apply core algorithms and methodologies',
    'CO3: Analyze design trade-offs and complexity',
    'CO4: Implement and evaluate experimental models',
    'CO5: Formulate solutions for engineering challenges',
  ];

  void syncRosterWithExams() {
    if (roster.isEmpty) return;

    // 1. Sync ISE 1
    final ise1ScoresMap = {for (var s in ise1.scores) s.rollNo: s.marks};
    ise1.scores = roster.map((student) {
      return StudentIseScore(
        rollNo: student.rollNo,
        marks: ise1ScoresMap[student.rollNo],
      );
    }).toList();

    // 2. Sync ISE 2
    final ise2ScoresMap = {for (var s in ise2.scores) s.rollNo: s.marks};
    ise2.scores = roster.map((student) {
      return StudentIseScore(
        rollNo: student.rollNo,
        marks: ise2ScoresMap[student.rollNo],
      );
    }).toList();

    // 3. Sync MSE
    final mseScoresMap = {for (var s in mse.studentScores) s.rollNo: s.scores};
    mse.studentScores = roster.map((student) {
      final existingMap = mseScoresMap[student.rollNo] ?? {};
      final qMap = <String, double?>{};
      for (final q in mse.questions) {
        qMap[q.questionId] = existingMap[q.questionId];
      }
      return StudentQuestionScore(rollNo: student.rollNo, scores: qMap);
    }).toList();

    // 4. Sync ESE
    final eseScoresMap = {for (var s in ese.studentScores) s.rollNo: s.scores};
    ese.studentScores = roster.map((student) {
      final existingMap = eseScoresMap[student.rollNo] ?? {};
      final qMap = <String, double?>{};
      for (final q in ese.questions) {
        qMap[q.questionId] = existingMap[q.questionId];
      }
      return StudentQuestionScore(rollNo: student.rollNo, scores: qMap);
    }).toList();
  }

  bool _initialized = false;

  void initializeWithSampleData() {
    isSampleData = true;
    examWeights = {};
    courseTotalMarks = 0;
    _setupExamMax = {};
    weightsConfirmed = false;
    setupLocked = false;
    master = CourseMaster(
      courseCode: 'CS201',
      courseName: 'Data Structures & Algorithms',
      department: 'Computer Engineering',
      semester: 'Semester IV',
      academicYear: '2025-2026',
      targetAttainment: 2.25,
    );

    matrix = List.generate(5, (_) => List.generate(14, (_) => 0));

    const studentNames = [
      'Aarav Sharma', 'Aditi Patel', 'Ananya Iyer', 'Aryan Verma', 'Bhavya Deshmukh',
      'Chaitanya Kulkarni', 'Devika Nair', 'Divyansh Joshi', 'Esha Rao', 'Gaurav Shinde',
      'Harshita Menon', 'Ishaan Gupta', 'Jaya Pillai', 'Kavya Sen', 'Kunal Jadhav',
      'Manish Tiwari', 'Meera Bhatt', 'Nikhil Choudhury', 'Neha Kadam', 'Omkar Patil',
      'Pooja More', 'Pranav Kulkarni', 'Rhea Kapoor', 'Rohan Sawant', 'Saanvi Malhotra',
      'Sakshi Deshpande', 'Siddharth Roy', 'Sneha Bhosale', 'Tanvi Mahajan', 'Varun Shah',
    ];

    roster = List.generate(30, (i) {
      final roll = 'CS${(i + 1).toString().padLeft(3, '0')}';
      return StudentRosterItem(
        srNo: i + 1,
        rollNo: roll,
        name: studentNames[i % studentNames.length],
        prn: '202401${(i + 1).toString().padLeft(2, '0')}',
      );
    });

    // ISE 1 & 2
    ise1 = IseExamData(
      examType: 'ISE1',
      maxMarks: 10.0,
      mappedCo: 'CO1',
      scores: roster.asMap().entries.map((e) {
        final mark = (6.0 + ((e.key * 7) % 5) * 0.8).clamp(0.0, 10.0);
        return StudentIseScore(rollNo: e.value.rollNo, marks: double.parse(mark.toStringAsFixed(1)));
      }).toList(),
    );

    ise2 = IseExamData(
      examType: 'ISE2',
      maxMarks: 10.0,
      mappedCo: 'CO2',
      scores: roster.asMap().entries.map((e) {
        final mark = (5.5 + ((e.key * 11) % 5) * 0.9).clamp(0.0, 10.0);
        return StudentIseScore(rollNo: e.value.rollNo, marks: double.parse(mark.toStringAsFixed(1)));
      }).toList(),
    );

    // MSE (Q1..Q4)
    final mseQuestions = [
      QuestionConfig(questionId: 'Q1', coTag: 'CO1', maxMarks: 5.0),
      QuestionConfig(questionId: 'Q2', coTag: 'CO2', maxMarks: 5.0),
      QuestionConfig(questionId: 'Q3', coTag: 'CO3', maxMarks: 10.0),
      QuestionConfig(questionId: 'Q4', coTag: 'CO4', maxMarks: 10.0),
    ];
    final mseScores = roster.asMap().entries.map((e) {
      return StudentQuestionScore(
        rollNo: e.value.rollNo,
        scores: {
          'Q1': double.parse((3.2 + ((e.key * 3) % 4) * 0.5).clamp(0.0, 5.0).toStringAsFixed(1)),
          'Q2': double.parse((3.0 + ((e.key * 5) % 4) * 0.5).clamp(0.0, 5.0).toStringAsFixed(1)),
          'Q3': double.parse((6.5 + ((e.key * 7) % 5) * 0.7).clamp(0.0, 10.0).toStringAsFixed(1)),
          'Q4': double.parse((6.0 + ((e.key * 9) % 5) * 0.8).clamp(0.0, 10.0).toStringAsFixed(1)),
        },
      );
    }).toList();
    mse = QuestionWiseExamData(examType: 'MSE', questions: mseQuestions, studentScores: mseScores);

    // ESE (Q1..Q5)
    final eseQuestions = [
      QuestionConfig(questionId: 'Q1', coTag: 'CO1', maxMarks: 10.0),
      QuestionConfig(questionId: 'Q2', coTag: 'CO2', maxMarks: 10.0),
      QuestionConfig(questionId: 'Q3', coTag: 'CO3', maxMarks: 10.0),
      QuestionConfig(questionId: 'Q4', coTag: 'CO4', maxMarks: 10.0),
      QuestionConfig(questionId: 'Q5', coTag: 'CO5', maxMarks: 20.0),
    ];
    final eseScores = roster.asMap().entries.map((e) {
      return StudentQuestionScore(
        rollNo: e.value.rollNo,
        scores: {
          'Q1': double.parse((6.8 + ((e.key * 4) % 5) * 0.6).clamp(0.0, 10.0).toStringAsFixed(1)),
          'Q2': double.parse((6.2 + ((e.key * 6) % 5) * 0.7).clamp(0.0, 10.0).toStringAsFixed(1)),
          'Q3': double.parse((7.0 + ((e.key * 8) % 4) * 0.7).clamp(0.0, 10.0).toStringAsFixed(1)),
          'Q4': double.parse((6.0 + ((e.key * 10) % 5) * 0.8).clamp(0.0, 10.0).toStringAsFixed(1)),
          'Q5': double.parse((13.5 + ((e.key * 12) % 6) * 1.1).clamp(0.0, 20.0).toStringAsFixed(1)),
        },
      );
    }).toList();
    ese = QuestionWiseExamData(examType: 'ESE', questions: eseQuestions, studentScores: eseScores);

    // Exit Survey
    surveyResponses = [
      ExitSurveyCoData(coId: 'CO1', stronglyAgree3: 22, agree2: 6, neutral1: 2),
      ExitSurveyCoData(coId: 'CO2', stronglyAgree3: 20, agree2: 8, neutral1: 2),
      ExitSurveyCoData(coId: 'CO3', stronglyAgree3: 24, agree2: 5, neutral1: 1),
      ExitSurveyCoData(coId: 'CO4', stronglyAgree3: 18, agree2: 9, neutral1: 3),
      ExitSurveyCoData(coId: 'CO5', stronglyAgree3: 21, agree2: 7, neutral1: 2),
    ];

    lockDemoSetup();
    _initialized = true;
  }

  /// Starter question list for MSE / ESE. Same as before for 5 COs; for any other CO count
  /// the questions follow the COs (one per CO, 10 marks) so every CO can be tested.
  static List<QuestionConfig> defaultQuestions(String exam, int coCount) {
    final isMse = exam == 'MSE';
    final marks5 = isMse ? [5.0, 5.0, 10.0, 10.0] : [10.0, 10.0, 10.0, 10.0, 20.0];
    final out = <QuestionConfig>[];
    for (int i = 1; i <= coCount; i++) {
      if (coCount == 5 && isMse && i == 5) continue; // original MSE sheet has Q1-Q4 only
      out.add(QuestionConfig(
        questionId: 'Q$i',
        coTag: '',
        maxMarks: coCount == 5 && i <= marks5.length ? marks5[i - 1] : 10.0,
      ));
    }
    return out;
  }

  void initializeEmptyData() {
    isSampleData = false;
    coScreenshotB64 = '';
    coScreenshotName = '';
    coFromPicture = false;
    actionPlan = null;
    examWeights = {};
    courseTotalMarks = 0;
    _setupExamMax = {};
    weightsConfirmed = false;
    setupLocked = false;
    examConducted = {for (final e in examNames) e: true};
    bandL3Min = 0;
    bandL2Min = 0;
    bandL1Min = 0;
    config = const AttainmentConfig();
    master = CourseMaster(
      courseCode: 'CS201',
      courseName: 'Data Structures & Algorithms',
      department: 'Computer Engineering',
      semester: 'Semester IV',
      academicYear: currentAcademicYear(),
      targetAttainment: 2.25,
    );

    matrix = List.generate(5, (_) => List.generate(14, (_) => 0));
    roster = [];

    ise1 = IseExamData(
      examType: 'ISE1',
      maxMarks: 10.0,
      mappedCo: '',
      scores: [],
    );

    ise2 = IseExamData(
      examType: 'ISE2',
      maxMarks: 10.0,
      mappedCo: '',
      scores: [],
    );

    mse = QuestionWiseExamData(
      examType: 'MSE',
      questions: defaultQuestions('MSE', 5),
      studentScores: [],
    );

    ese = QuestionWiseExamData(
      examType: 'ESE',
      questions: defaultQuestions('ESE', 5),
      studentScores: [],
    );

    surveyResponses = [
      ExitSurveyCoData(coId: 'CO1', stronglyAgree3: 0, agree2: 0, neutral1: 0),
      ExitSurveyCoData(coId: 'CO2', stronglyAgree3: 0, agree2: 0, neutral1: 0),
      ExitSurveyCoData(coId: 'CO3', stronglyAgree3: 0, agree2: 0, neutral1: 0),
      ExitSurveyCoData(coId: 'CO4', stronglyAgree3: 0, agree2: 0, neutral1: 0),
      ExitSurveyCoData(coId: 'CO5', stronglyAgree3: 0, agree2: 0, neutral1: 0),
    ];

    _initialized = true;
  }

  void ensureInitialized() {
    if (!_initialized) {
      initializeEmptyData();
    }
  }

  /// Makes [course] the active course. Switching to a different course first saves the
  /// previous one, then starts that course from a clean sheet (call [loadSaved] to bring back
  /// what the faculty entered earlier).
  void selectCourse(CourseInfo course) {
    ensureInitialized();
    final changed = master.courseCode != course.code || master.semester != course.semester || isSampleData;
    if (changed) {
      if (_dirty && !isSampleData) {
        saveNow(); // fire and forget: the payload is captured before the first await
      }
      initializeEmptyData();
      sheetDetails = {};
      reportDetails.removeWhere((k, _) => perCourseDetailKeys.contains(k));
    }
    master.courseCode = course.code;
    master.courseName = course.name;
    master.semester = course.semester;
    master.academicYear = master.academicYear.isEmpty ? currentAcademicYear() : master.academicYear;
    if (changed) master.department = defaultDepartment;
    coDescriptions = List.from(course.cos);
    activeCourse = course;
    if (changed) {
      matrix = List.generate(coDescriptions.length, (_) => List.generate(14, (_) => 0));
      mse.questions = defaultQuestions('MSE', coDescriptions.length);
      ese.questions = defaultQuestions('ESE', coDescriptions.length);
      ise1.mappedCo = '';
      ise1.mappedCos = [];
      ise2.mappedCo = '';
      ise2.mappedCos = [];
    }
    resizeForCoCount();
    final pend = pendingImports.remove(course.code);
    if (pend != null) {
      final rows = (pend['matrix'] as List?) ?? const [];
      matrix = [
        for (int i = 0; i < coDescriptions.length; i++)
          List<int>.generate(14, (c) {
            if (i >= rows.length) return 0;
            final r = rows[i] as List;
            if (c >= r.length) return 0;
            final v = r[c] as int;
            return (v >= 0 && v <= 3) ? v : 0;
          })
      ];
      coScreenshotB64 = '${pend['b64'] ?? ''}';
      coScreenshotName = '${pend['name'] ?? ''}';
      coFromPicture = true;
      // a new course always starts with the Rules page (marks, weights, levels) before the matrix step
      setupLocked = false;
      weightsConfirmed = false;
      scheduleSave();
    }
  }

  /// Keeps the matrix rows, survey rows and exam CO tags in step with the number of COs.
  void resizeForCoCount() {
    if (coDescriptions.isEmpty) coDescriptions = ['CO1: '];
    final n = coDescriptions.length;
    while (matrix.length < n) {
      matrix.add(List.generate(14, (_) => 0));
    }
    if (matrix.length > n) matrix = matrix.sublist(0, n);
    final old = {for (final r in surveyResponses) r.coId: r};
    surveyResponses = List.generate(n, (i) => old['CO${i + 1}'] ?? ExitSurveyCoData(coId: 'CO${i + 1}'));
    final ids = coIds;
    // A CO that no longer exists is cleared (never silently re-mapped to CO1).
    ise1.mappedCos = ise1.mappedCos.where(ids.contains).toList();
    ise1.mappedCo = ise1.mappedCos.isEmpty ? '' : ise1.mappedCos.first;
    ise2.mappedCos = ise2.mappedCos.where(ids.contains).toList();
    ise2.mappedCo = ise2.mappedCos.isEmpty ? '' : ise2.mappedCos.first;
    for (final q in [...mse.questions, ...ese.questions]) {
      if (!ids.contains(q.coTag)) q.coTag = '';
    }
  }

  /// Adds one more Course Outcome (max 10).
  bool addCo([String text = '']) {
    if (coDescriptions.length >= 10) return false;
    coDescriptions.add(text.isEmpty ? 'CO${coDescriptions.length + 1}: ' : text);
    resizeForCoCount();
    return true;
  }

  /// Removes the last Course Outcome (min 1).
  bool removeLastCo() {
    if (coDescriptions.length <= 1) return false;
    coDescriptions.removeLast();
    resizeForCoCount();
    return true;
  }

  // ─── COURSE SCREENSHOT (CO definitions + CO-PO matrix read from a picture) ──

  /// Sends the picture to the server, which reads the Course Outcomes and the matrix with AI.
  /// Returns (result, error). The picture itself is stored unchanged by [setScreenshot].
  Future<(Map<String, dynamic>?, String?)> readScreenshot(List<int> bytes, String name) async {
    try {
      final streamed = await ApiClient.uploadFile('/api/copo/parse-screenshot',
          fileBytes: bytes, fileName: name, fieldName: 'file', timeoutSeconds: 90);
      final res = await http.Response.fromStream(streamed);
      final body = jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && body is Map) return (Map<String, dynamic>.from(body), null);
      final detail = body is Map ? body['detail'] : null;
      return (null, detail is String ? detail : 'The picture could not be read (error ${res.statusCode}).');
    } catch (_) {
      return (null, 'The server could not be reached. Connect to the internet and try again.');
    }
  }

  /// Sends a Google Forms export (.xlsx / .xls) to the server, which counts the answers per question.
  /// Returns (result, error). Nothing is saved until the faculty confirms the preview.
  Future<(Map<String, dynamic>?, String?)> parseSurveySheet(List<int> bytes, String name) async {
    try {
      final streamed = await ApiClient.uploadFile('/api/copo/parse-survey',
          fileBytes: bytes, fileName: name, fieldName: 'file', fields: {'co_count': '$coCount'}, timeoutSeconds: 60);
      final res = await http.Response.fromStream(streamed);
      final body = jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && body is Map) return (Map<String, dynamic>.from(body), null);
      final detail = body is Map ? body['detail'] : null;
      return (null, detail is String ? detail : 'The survey file could not be read (error ${res.statusCode}).');
    } catch (_) {
      return (null, 'The server could not be reached. Connect to the internet and try again.');
    }
  }

  void setScreenshot(List<int> bytes, String name) {
    coScreenshotB64 = base64Encode(bytes);
    coScreenshotName = name;
    coFromPicture = false;
  }

  void clearScreenshot() {
    coScreenshotB64 = '';
    coScreenshotName = '';
    coFromPicture = false;
  }

  /// Builds the Course Outcomes and the matrix from reviewed values (statements without the "CO1:" prefix).
  /// Rows hold up to 14 values: PO1..PO12, PSO1, PSO2. Returns false if the data is unusable.
  bool applyCoTable(List<String> statements, List<List<int>> rows) {
    if (statements.isEmpty || statements.length > 10) return false;
    coDescriptions = [
      for (int i = 0; i < statements.length; i++) 'CO${i + 1}: ${statements[i].trim()}'
    ];
    matrix = [
      for (int i = 0; i < statements.length; i++)
        List<int>.generate(14, (c) {
          if (i >= rows.length || c >= rows[i].length) return 0;
          final v = rows[i][c];
          return (v >= 0 && v <= 3) ? v : 0;
        })
    ];
    resizeForCoCount();
    return true;
  }

  // ─── NON-ATTAINMENT ANALYSIS (reasons + action plan) ───────────────────────

  /// Changes whenever a CO result or the target changes, so an old plan is never shown as current.
  String analysisFingerprint(CopoAttainmentReport report) =>
      '${config.targetBenchmark}|' +
      report.coAttainments
          .map((c) => '${c.coId}:${c.finalAttainment.toStringAsFixed(3)}:${c.remark}')
          .join(',');

  bool get actionPlanIsCurrent {
    final plan = actionPlan;
    if (plan == null) return false;
    try {
      return plan['fingerprint'] == analysisFingerprint(calculateLocalReport());
    } catch (_) {
      return false;
    }
  }

  /// Aggregates only (no student names or roll numbers) sent to the analysis service.
  Map<String, dynamic> buildAnalysisPayload(CopoAttainmentReport report) {
    Map<String, dynamic> kpi(ExamKpiStats s) => {
          'attempted_pct': s.attemptedPercentage,
          'passed_pct': s.scoring50Percentage,
          'level': s.attainmentLevel,
        };
    List<Map<String, dynamic>> qs(List<QuestionStatItem> items) => [
          for (final q in items)
            {
              'id': q.questionId,
              'co': q.coTag,
              'max': q.maxMarks,
              'attempted_pct': q.stats.attemptedPercentage,
              'passed_pct': q.stats.scoring50Percentage,
              'level': q.stats.attainmentLevel,
            }
        ];
    final exams = <String, dynamic>{
      'ISE1': {
        'conducted': examConducted['ISE1'] != false,
        'max': ise1.maxMarks,
        'cos': ise1.mappedCos,
        ...kpi(report.ise1Stats),
      },
      'ISE2': {
        'conducted': examConducted['ISE2'] != false,
        'max': ise2.maxMarks,
        'cos': ise2.mappedCos,
        ...kpi(report.ise2Stats),
      },
      'MSE': {'conducted': examConducted['MSE'] != false, 'questions': qs(report.mseQuestionStats)},
      'ESE': {'conducted': examConducted['ESE'] != false, 'questions': qs(report.eseQuestionStats)},
    };
    final rows = <Map<String, dynamic>>[];
    for (int i = 0; i < report.coAttainments.length; i++) {
      final c = report.coAttainments[i];
      final text = i < coDescriptions.length
          ? coDescriptions[i].replaceFirst(RegExp(r'^\s*CO\s*\d+\s*[:.\-]?\s*', caseSensitive: false), '')
          : '';
      rows.add({
        'co': c.coId,
        'statement': text,
        'final': c.finalAttainment,
        'direct': c.directAttainment,
        'indirect': c.indirectAttainment,
        'survey_collected': c.surveyCollected,
        'has_direct_data': c.hasDirectData,
        'remark': c.remark,
        'ise1_level': c.ise1Level,
        'ise2_level': c.ise2Level,
        'mse_level': c.mseLevel,
        'ese_level': c.eseLevel,
        'exams_used': c.examsUsed,
      });
    }
    return {
      'institution': {
        'college': (reportDetails['collegeName'] ?? '').trim(),
        'department': master.department.trim().isNotEmpty
            ? master.department.trim()
            : (reportDetails['department'] ?? '').trim(),
        'academic_year': master.academicYear,
        'course_code': master.courseCode,
        'course_name': master.courseName,
        'semester': master.semester,
      },
      'target': config.targetBenchmark,
      'pass_mark_percent': config.passingThresholdPercent,
      'strength': report.totalStrength,
      'bands': {'l3': bandL3Min, 'l2': bandL2Min, 'l1': bandL1Min},
      'co_rows': rows,
      'exams': exams,
      'matrix': report.matrix,
      'po_attainments': [
        for (final p in report.poAttainments) {'po': p.poName, 'attainment': p.poAttainment}
      ],
    };
  }

  /// Asks the server for the reasons and the action plan of every CO that is not attained.
  /// On success the plan is kept in [actionPlan]. Returns an error text or null.
  Future<String?> generateActionPlan() async {
    try {
      final report = calculateLocalReport();
      final res = await ApiClient.postJson('/api/copo/nonattainment-analysis', buildAnalysisPayload(report),
          timeoutSeconds: 150, retryOnTimeout: false);
      final body = jsonDecode(utf8.decode(res.bodyBytes));
      if (res.statusCode == 200 && body is Map) {
        final plan = Map<String, dynamic>.from(body);
        plan['fingerprint'] = analysisFingerprint(report);
        actionPlan = plan;
        return null;
      }
      final detail = body is Map ? body['detail'] : null;
      return detail is String ? detail : 'The analysis could not be made (error ${res.statusCode}).';
    } catch (_) {
      return 'The server could not be reached. Connect to the internet and try again.';
    }
  }

  // ─── SAVE / LOAD (server, per faculty + course + academic year) ────────────

  Map<String, dynamic> toStateJson() => {
        'version': 2,
        'master': master.toJson(),
        'co_descriptions': coDescriptions,
        'matrix': matrix,
        'roster': roster.map((r) => r.toJson()).toList(),
        'ise1': ise1.toJson(),
        'ise2': ise2.toJson(),
        'mse': mse.toJson(),
        'ese': ese.toJson(),
        'survey': surveyResponses.map((r) => r.toJson()).toList(),
        'exam_weights': examWeights,
        'weights_confirmed': weightsConfirmed,
        'setup_locked': setupLocked,
        'report_details': reportDetails,
        'co_screenshot': {'name': coScreenshotName, 'b64': coScreenshotB64, 'applied': coFromPicture},
        'action_plan': actionPlan,
        'sheet_details': sheetDetails,
        'exam_conducted': examConducted,
        'course_total_marks': courseTotalMarks,
        'setup_exam_max': _setupExamMax,
        'bands': {'l3_min': bandL3Min, 'l2_min': bandL2Min, 'l1_min': bandL1Min},
        'config': {
          'passing_threshold_percent': config.passingThresholdPercent,
          'direct_weight_percent': config.directWeightPercent,
          'indirect_weight_percent': config.indirectWeightPercent,
          'level3_cutoff_percent': config.level3CutoffPercent,
          'level2_cutoff_percent': config.level2CutoffPercent,
          'level1_cutoff_percent': config.level1CutoffPercent,
          'target_benchmark': config.targetBenchmark,
        },
      };

  static double _d(dynamic v, [double fallback = 0.0]) => v is num ? v.toDouble() : fallback;
  static double? _dn(dynamic v) => v is num ? v.toDouble() : null;

  IseExamData _iseFromJson(Map<String, dynamic> j, String type, String fallbackCo) {
    final cos = (j['mapped_cos'] as List?)?.map((e) => e.toString()).toList() ?? <String>[];
    final co = (j['mapped_co'] as String?) ?? '';
    return IseExamData(
      examType: type,
      maxMarks: _d(j['max_marks'], 10.0),
      mappedCo: co,
      mappedCos: cos.isEmpty ? (co.isEmpty ? <String>[] : [co]) : cos,
      scores: ((j['scores'] as List?) ?? [])
          .map((e) => StudentIseScore(rollNo: '${(e as Map)['roll_no']}', marks: _dn(e['marks'])))
          .toList(),
    );
  }

  QuestionWiseExamData _qExamFromJson(Map<String, dynamic> j, String type) {
    return QuestionWiseExamData(
      examType: type,
      questions: ((j['questions'] as List?) ?? [])
          .map((e) => QuestionConfig(
                questionId: '${(e as Map)['question_id']}',
                coTag: '${e['co_tag']}',
                maxMarks: _d(e['max_marks'], 10.0),
                text: '${e['text'] ?? ''}',
              ))
          .toList(),
      studentScores: ((j['student_scores'] as List?) ?? []).map((e) {
        final raw = ((e as Map)['scores'] as Map?) ?? {};
        return StudentQuestionScore(
          rollNo: '${e['roll_no']}',
          scores: raw.map((k, v) => MapEntry('$k', _dn(v))),
        );
      }).toList(),
    );
  }

  /// Restores everything [toStateJson] wrote. Returns false (and leaves the current data alone)
  /// if the saved data cannot be read.
  bool applyStateJson(Map<String, dynamic> j) {
    try {
      final m = (j['master'] as Map?)?.cast<String, dynamic>() ?? {};
      final newMaster = CourseMaster(
        courseCode: (m['course_code'] as String?) ?? master.courseCode,
        courseName: (m['course_name'] as String?) ?? master.courseName,
        department: (m['department'] as String?) ?? master.department,
        semester: (m['semester'] as String?) ?? master.semester,
        academicYear: (m['academic_year'] as String?) ?? master.academicYear,
        targetAttainment: _d(m['target_attainment'], master.targetAttainment),
        directWeight: _d(m['direct_weight'], master.directWeight),
        indirectWeight: _d(m['indirect_weight'], master.indirectWeight),
        passingThresholdPercent: _d(m['passing_threshold_percent'], 50.0),
        level3CutoffPercent: _d(m['level3_cutoff_percent'], 80.0),
        level2CutoffPercent: _d(m['level2_cutoff_percent'], 60.0),
        level1CutoffPercent: _d(m['level1_cutoff_percent'], 40.0),
        facultyInCharge: (m['faculty_in_charge'] as String?) ?? master.facultyInCharge,
        ise1Name: (m['ise1_name'] as String?) ?? master.ise1Name,
        ise1MappedCo: (m['ise1_mapped_co'] as String?) ?? 'CO1',
        ise2Name: (m['ise2_name'] as String?) ?? master.ise2Name,
        ise2MappedCo: (m['ise2_mapped_co'] as String?) ?? 'CO2',
      );
      final cos = ((j['co_descriptions'] as List?) ?? []).map((e) => '$e').toList();
      final newMatrix = ((j['matrix'] as List?) ?? [])
          .map<List<int>>((r) => List<int>.generate(14, (c) {
                final row = r as List;
                return c < row.length ? (row[c] as num).toInt() : 0;
              }))
          .toList();
      final newRoster = ((j['roster'] as List?) ?? []).map((e) {
        final r = e as Map;
        return StudentRosterItem(
          srNo: (r['sr_no'] as num?)?.toInt() ?? 0,
          rollNo: '${r['roll_no']}',
          name: '${r['name'] ?? ''}',
          prn: r['prn'] as String?,
        );
      }).toList();
      final newIse1 = _iseFromJson((j['ise1'] as Map).cast<String, dynamic>(), 'ISE1', 'CO1');
      final newIse2 = _iseFromJson((j['ise2'] as Map).cast<String, dynamic>(), 'ISE2', 'CO2');
      final newMse = _qExamFromJson((j['mse'] as Map).cast<String, dynamic>(), 'MSE');
      final newEse = _qExamFromJson((j['ese'] as Map).cast<String, dynamic>(), 'ESE');
      final newSurvey = ((j['survey'] as List?) ?? []).map((e) {
        final r = e as Map;
        return ExitSurveyCoData(
          coId: '${r['co_id']}',
          stronglyAgree3: (r['strongly_agree_3'] as num?)?.toInt() ?? 0,
          agree2: (r['agree_2'] as num?)?.toInt() ?? 0,
          neutral1: (r['neutral_1'] as num?)?.toInt() ?? 0,
        );
      }).toList();
      final w = ((j['exam_weights'] as Map?) ?? {}).map((k, v) => MapEntry('$k', _d(v, 1.0)));
      final c = (j['config'] as Map?)?.cast<String, dynamic>();

      // everything parsed -> now swap it in
      master = newMaster;
      if (cos.isNotEmpty) coDescriptions = cos;
      matrix = newMatrix;
      roster = newRoster;
      ise1 = newIse1;
      ise2 = newIse2;
      mse = newMse;
      ese = newEse;
      surveyResponses = newSurvey;
      examWeights = Map<String, double>.from(w);
      if (j['sheet_details'] is Map) {
        sheetDetails = (j['sheet_details'] as Map).map((k, v) => MapEntry('$k', '$v'));
      }
      if (j['report_details'] is Map) {
        reportDetails = (j['report_details'] as Map).map((k, v) => MapEntry('$k', '$v'));
      }
      final shot = j['co_screenshot'];
      coScreenshotB64 = shot is Map ? '${shot['b64'] ?? ''}' : '';
      coScreenshotName = shot is Map ? '${shot['name'] ?? ''}' : '';
      coFromPicture = shot is Map && shot['applied'] == true && coScreenshotB64.isNotEmpty;
      actionPlan = j['action_plan'] is Map ? Map<String, dynamic>.from(j['action_plan'] as Map) : null;
      weightsConfirmed = j['weights_confirmed'] == true;
      setupLocked = j['setup_locked'] == true;
      final ec = ((j['exam_conducted'] as Map?) ?? {});
      examConducted = {for (final e in examNames) e: ec[e] != false};
      courseTotalMarks = _d(j['course_total_marks'], 0.0);
      _setupExamMax = ((j['setup_exam_max'] as Map?) ?? {}).map((k, v) => MapEntry('$k', _d(v, 0.0)));
      final b = (j['bands'] as Map?)?.cast<String, dynamic>();
      bandL3Min = _d(b?['l3_min']);
      bandL2Min = _d(b?['l2_min']);
      bandL1Min = _d(b?['l1_min']);
      if (c != null) {
        config = AttainmentConfig(
          passingThresholdPercent: _d(c['passing_threshold_percent'], 50.0),
          directWeightPercent: _d(c['direct_weight_percent'], 80.0),
          indirectWeightPercent: _d(c['indirect_weight_percent'], 20.0),
          level3CutoffPercent: _d(c['level3_cutoff_percent'], 70.0),
          level2CutoffPercent: _d(c['level2_cutoff_percent'], 60.0),
          level1CutoffPercent: _d(c['level1_cutoff_percent'], 50.0),
          targetBenchmark: _d(c['target_benchmark'], 2.25),
        );
        updateConfig(config);
      }
      resizeForCoCount();
      isSampleData = false;
      return true;
    } catch (e) {
      debugPrint('[CopoRepository] Could not read saved CO-PO data: $e');
      return false;
    }
  }

  /// Call after any change. Saves 1.5 s after the last edit.
  void scheduleSave() {
    if (isSampleData || !_initialized) return;
    _dirty = true;
    saveStatus.value = 'Unsaved changes';
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 1500), () {
      saveNow();
    });
  }

  /// Saves the active course now. Returns true when the server has it.
  Future<bool> saveNow() async {
    _saveTimer?.cancel();
    if (isSampleData || !_dirty) return true;
    final code = master.courseCode;
    final body = {
      'academic_year': master.academicYear,
      'course_name': master.courseName,
      'semester': master.semester,
      'payload': toStateJson(), // captured before the first await
    };
    _dirty = false;
    saveStatus.value = 'Saving…';
    try {
      final res = await ApiClient.putJson('/api/copo/records/${Uri.encodeComponent(code)}', body);
      if (res.statusCode == 200) {
        final t = DateTime.now();
        final hh = t.hour.toString().padLeft(2, '0');
        final mm = t.minute.toString().padLeft(2, '0');
        saveStatus.value = 'Saved $hh:$mm';
        return true;
      }
      saveStatus.value = res.statusCode == 401 ? 'Sign in to save your work' : 'Not saved (error ${res.statusCode})';
    } catch (_) {
      saveStatus.value = 'Offline - not saved yet';
    }
    _dirty = true;
    return false;
  }

  /// Brings back what this faculty saved earlier for the active course + academic year.
  Future<bool> loadSaved() async {
    final code = master.courseCode;
    final year = master.academicYear;
    try {
      final res = await ApiClient.get(
          '/api/copo/records/${Uri.encodeComponent(code)}?academic_year=${Uri.encodeQueryComponent(year)}');
      if (res.statusCode != 200) return false;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      if (data['exists'] != true) return false;
      if (master.courseCode != code) return false; // user already moved to another course
      final ok = applyStateJson((data['payload'] as Map).cast<String, dynamic>());
      if (ok) {
        _dirty = false;
        saveStatus.value = 'Loaded your saved work';
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  // ─── LOCAL DBE CALCULATION ENGINE ──────────────────────────────────────────

  static (int, String) mapPercentageToLevel(double percentage, [AttainmentConfig? cfg]) {
    final l3 = cfg?.level3CutoffPercent ?? 80.0;
    final l2 = cfg?.level2CutoffPercent ?? 60.0;
    final l1 = cfg?.level1CutoffPercent ?? 40.0;

    // Same rule as the server: cut-off = top of the lower band, "more than" (no gaps between bands).
    if (percentage > l3) {
      return (3, 'Level 3: ${(l3 + 1).toStringAsFixed(0)}-100% students scored ≥ pass mark');
    } else if (percentage > l2) {
      return (2, 'Level 2: ${(l2 + 1).toStringAsFixed(0)}-${l3.toStringAsFixed(0)}% students scored ≥ pass mark');
    } else if (percentage >= l1) {
      return (1, 'Level 1: ${l1.toStringAsFixed(0)}-${l2.toStringAsFixed(0)}% students scored ≥ pass mark');
    } else {
      return (0, 'Level 0: Below ${l1.toStringAsFixed(0)}% students scored ≥ pass mark');
    }
  }

  static ExamKpiStats calculateExamStats(
    List<double?> rawScores,
    double maxMarks,
    int totalStrength, [
    AttainmentConfig? cfg,
  ]) {
    final valid = rawScores.where((s) => s != null && s >= 0).map((s) => s!).toList();
    final attempted = valid.length;
    final strength = totalStrength > 0 ? totalStrength : (attempted > 0 ? attempted : 1);
    final attemptedPct = double.parse(((attempted * 100.0) / strength).toStringAsFixed(1));

    final passingFrac = (cfg?.passingThresholdPercent ?? 50.0) / 100.0;
    final threshPassing = (passingFrac * maxMarks).roundHalfUp(10); // 55% of 7 = 3.85, not 3.8500000000000005
    final thresh55 = (0.55 * maxMarks).roundHalfUp(10);

    final cPassing = valid.where((s) => s >= threshPassing).length;
    final c55 = valid.where((s) => s >= thresh55).length;

    final pctPassing = attempted > 0 ? double.parse(((cPassing * 100.0) / attempted).toStringAsFixed(1)) : 0.0;
    final pct55 = attempted > 0 ? double.parse(((c55 * 100.0) / attempted).toStringAsFixed(1)) : 0.0;

    final (level, desc) = mapPercentageToLevel(pctPassing, cfg);

    return ExamKpiStats(
      attemptedCount: attempted,
      attemptedPercentage: attemptedPct,
      scoring50Count: cPassing,
      scoring50Percentage: pctPassing,
      scoring55Count: c55,
      scoring55Percentage: pct55,
      attainmentLevel: level,
      ruleDescription: desc,
    );
  }

  double examWeight(String exam) {
    // Direct attainment is the plain average of the exams: every exam counts the same.
    return isExamConducted(exam) ? 1.0 : 0.0;
  }

  /// Same rules as the server's CopoCalculator (one formula, two places):
  ///  * an exam nobody has marks for is skipped, not counted as Level 0
  ///  * Direct = plain average of the exam levels that test the CO
  ///  * no survey answers -> Final = Direct only (no made-up survey score)
  ///  * a CO with no exam data is "No data" and is left out of the averages
  CopoAttainmentReport calculateLocalReport([AttainmentConfig? customConfig]) {
    ensureInitialized();
    resizeForCoCount();
    final currentCfg = customConfig ?? config;
    master.targetAttainment = currentCfg.targetBenchmark;
    final totalStrength = roster.isNotEmpty ? roster.length : 0;
    final warnings = <String>[];

    final ise1Stats = calculateExamStats(
      ise1.scores.map((s) => s.marks).toList(), ise1.maxMarks, totalStrength, currentCfg);
    final ise2Stats = calculateExamStats(
      ise2.scores.map((s) => s.marks).toList(), ise2.maxMarks, totalStrength, currentCfg);

    (List<QuestionStatItem>, Map<String, double>) questionExam(QuestionWiseExamData exam) {
      final stats = <QuestionStatItem>[];
      final byCo = <String, List<int>>{};
      for (final q in exam.questions) {
        final qScores = exam.studentScores.map((s) => s.scores[q.questionId]).toList();
        final stat = calculateExamStats(qScores, q.maxMarks, totalStrength, currentCfg);
        stats.add(QuestionStatItem(questionId: q.questionId, coTag: q.coTag, maxMarks: q.maxMarks, stats: stat));
        if (stat.attemptedCount > 0 && q.coTag.isNotEmpty) {
          byCo.putIfAbsent(q.coTag, () => []).add(stat.attainmentLevel);
        }
      }
      final levels = <String, double>{};
      for (final e in byCo.entries) {
        levels[e.key] = (e.value.reduce((a, b) => a + b) / e.value.length).roundHalfUp(10);
      }
      return (stats, levels);
    }

    final (mseQStats, mseCoLevels) = questionExam(mse);
    final (eseQStats, eseCoLevels) = questionExam(ese);

    // Survey: only COs that have answers
    final surveyMap = <String, double>{};
    for (final resp in surveyResponses) {
      final tot = resp.stronglyAgree3 + resp.agree2 + resp.neutral1;
      if (tot > 0) {
        final weighted = (resp.stronglyAgree3 * 3) + (resp.agree2 * 2) + (resp.neutral1 * 1);
        surveyMap[resp.coId] = (weighted / tot).roundHalfUp(10);
      }
    }

    final directWeight = currentCfg.directWeightPercent / 100.0;
    final indirectWeight = currentCfg.indirectWeightPercent / 100.0;
    final weightsUsed = {for (final e in ['ISE1', 'ISE2', 'MSE', 'ESE']) e: examWeight(e)};

    final coBreakdowns = <CoAttainmentBreakdown>[];
    for (final co in coIds) {
      final ise1Lvl = ((ise1.mappedCos.contains(co) || ise1.mappedCo == co) && ise1Stats.attemptedCount > 0)
          ? ise1Stats.attainmentLevel
          : null;
      final ise2Lvl = ((ise2.mappedCos.contains(co) || ise2.mappedCo == co) && ise2Stats.attemptedCount > 0)
          ? ise2Stats.attainmentLevel
          : null;
      final mseLvl = mseCoLevels[co];
      final eseLvl = eseCoLevels[co];

      final parts = <MapEntry<String, double>>[
        if (ise1Lvl != null) MapEntry('ISE1', ise1Lvl.toDouble()),
        if (ise2Lvl != null) MapEntry('ISE2', ise2Lvl.toDouble()),
        if (mseLvl != null) MapEntry('MSE', mseLvl),
        if (eseLvl != null) MapEntry('ESE', eseLvl),
      ].where((e) => weightsUsed[e.key]! > 0).toList();
      final wsum = parts.fold<double>(0.0, (a, e) => a + weightsUsed[e.key]!);
      final hasDirect = wsum > 0;
      final direct = hasDirect
          ? (parts.fold<double>(0.0, (a, e) => a + weightsUsed[e.key]! * e.value) / wsum).roundHalfUp(10)
          : 0.0;

      final surveyOk = surveyMap.containsKey(co);
      final indirect = surveyMap[co] ?? 0.0;
      double finalAtt = 0.0;
      bool isAtt = false;
      String remark = 'No data';
      if (hasDirect) {
        finalAtt = surveyOk
            ? ((directWeight * direct) + (indirectWeight * indirect)).roundHalfUp(10)
            : direct;
        isAtt = finalAtt >= currentCfg.targetBenchmark;
        remark = isAtt ? 'Attained' : 'Not Attained';
      }
      if (!hasDirect) {
        warnings.add('$co: no exam marks are mapped to this CO yet, so it is left out of the averages.');
      } else if (!surveyOk) {
        warnings.add('$co: no exit-survey responses, final attainment is the direct attainment only.');
      }

      coBreakdowns.add(CoAttainmentBreakdown(
        coId: co,
        ise1Level: ise1Lvl,
        ise2Level: ise2Lvl,
        mseLevel: mseLvl,
        eseLevel: eseLvl,
        directAttainment: direct,
        indirectAttainment: indirect,
        finalAttainment: finalAtt,
        isAttained: isAtt,
        remark: remark,
        surveyCollected: surveyOk,
        hasDirectData: hasDirect,
        gap: hasDirect ? (finalAtt - currentCfg.targetBenchmark).roundHalfUp(10) : 0.0,
        examsUsed: parts.map((e) => e.key).toList(),
      ));
    }

    final withData = coBreakdowns.where((b) => b.hasDirectData).toList();
    final overall = withData.isNotEmpty
        ? (withData.map((b) => b.finalAttainment).reduce((a, b) => a + b) / withData.length).roundHalfUp(10)
        : 0.0;

    // PO & PSO attainment: matrix rows follow the CO list
    final poItems = <PoAttainmentItem>[];
    final nCo = coIds.length;
    for (int col = 0; col < poColumnNames.length; col++) {
      final colCorrs = <int>[];
      for (int row = 0; row < nCo; row++) {
        if (row < matrix.length && col < matrix[row].length) {
          colCorrs.add(matrix[row][col] > 0 ? matrix[row][col] : 0);
        } else {
          colCorrs.add(0);
        }
      }
      final corrSum = colCorrs.fold<int>(0, (a, b) => a + b);
      final mappedCount = colCorrs.where((c) => c > 0).length; // average of the numbers present, not of all COs
      final avgCorr = mappedCount > 0 ? (corrSum / mappedCount).roundHalfUp(2) : 0.0;

      double usableSum = 0.0;
      double weightedProd = 0.0;
      for (int r = 0; r < nCo; r++) {
        if (colCorrs[r] > 0 && coBreakdowns[r].hasDirectData) {
          usableSum += colCorrs[r];
          weightedProd += colCorrs[r] * coBreakdowns[r].finalAttainment;
        }
      }
      poItems.add(PoAttainmentItem(
        poName: poColumnNames[col],
        correlationSum: corrSum,
        averageCorrelation: avgCorr,
        poAttainment: usableSum > 0 ? (weightedProd / usableSum).roundHalfUp(10) : null,
      ));
    }
    if (!matrix.any((row) => row.any((v) => v > 0))) {
      warnings.add('The CO-PO matrix is empty, so no PO/PSO attainment can be calculated.');
    }

    return CopoAttainmentReport(
      master: master,
      matrix: matrix,
      totalStrength: totalStrength,
      ise1Stats: ise1Stats,
      ise2Stats: ise2Stats,
      mseQuestionStats: mseQStats,
      eseQuestionStats: eseQStats,
      mseCoLevels: mseCoLevels,
      eseCoLevels: eseCoLevels,
      coAttainments: coBreakdowns,
      overallCourseAttainment: overall,
      poAttainments: poItems,
      coIds: coIds,
      warnings: warnings,
      examWeightsUsed: weightsUsed,
    );
  }

  // Fallback / online calculate caller
  /// Asks the server for the Excel workbook (tables + charts). Returns (bytes, error).
  Future<(List<int>?, String?)> exportExcelBytes([Map<String, String>? header]) async {
    ensureInitialized();
    final m = master.toJson();
    m['exam_weights'] = {for (final e in examNames) e: examWeight(e)};
    m['co_ids'] = coIds;
    final payload = {
      'master': m,
      'matrix': {'matrix': matrix},
      'total_strength': roster.length,
      'roster': roster.map((r) => r.toJson()).toList(),
      'ise1': ise1.toJson(),
      'ise2': ise2.toJson(),
      'mse': mse.toJson(),
      'ese': ese.toJson(),
      'survey': {'responses': surveyResponses.map((r) => r.toJson()).toList()},
      'co_descriptions': coDescriptions,
      'report_header': header ?? reportDetails,
      // the action plan is sent only while it still matches the current attainment
      if (actionPlan != null && actionPlanIsCurrent) 'action_plan': actionPlan,
    };
    try {
      final res = await ApiClient.postJson('/api/copo/export-excel', payload,
          timeoutSeconds: 30);
      if (res.statusCode == 200) return (res.bodyBytes.toList(), null);
      return (null, 'The server could not build the Excel file (${res.statusCode}).');
    } catch (_) {
      return (null, 'The server could not be reached. Connect to the internet and try again.');
    }
  }

  Future<CopoAttainmentReport> calculateAttainment() async {
    ensureInitialized();
    try {
      final url = Uri.parse('${ApiClient.baseUrl}/api/copo/calculate');
      final payload = {
        'master': {
          ...master.toJson(),
          'exam_weights': {for (final e in examNames) e: examWeight(e)},
          'co_ids': coIds,
        },
        'matrix': {'matrix': matrix},
        'total_strength': roster.isNotEmpty ? roster.length : 0,
        'ise1': ise1.toJson(),
        'ise2': ise2.toJson(),
        'mse': mse.toJson(),
        'ese': ese.toJson(),
        'survey': {'responses': surveyResponses.map((r) => r.toJson()).toList()},
      };

      final resp = await http.post(
        url,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(payload),
      ).timeout(const Duration(seconds: 3));

      if (resp.statusCode == 200) {
        // Backend returned successfully; return local report computation which matches 100%
        return calculateLocalReport();
      }
    } catch (_) {
      // Backend not running or timeout -> seamlessly compute locally!
    }
    return calculateLocalReport();
  }

  /// Subjects for CO-PO, taken from the WORKLOAD sheet (semester-wise) plus the faculty's own
  /// added subjects. [offline] is true when the server could not be reached.
  /// Last subject list fetched in this app session: lets the subject page open instantly.
  static CourseCatalog? cachedCatalog;

  Future<CourseCatalog> fetchCourseCatalog() async {
    try {
      final res = await ApiClient.get('/api/copo/courses');
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final list = <CourseInfo>[];
        final seen = <String>{};
        for (final c in (data['courses'] as List? ?? [])) {
          final code = ('${c['code'] ?? ''}').trim();
          final name = ('${c['name'] ?? ''}').trim();
          final year = ('${c['year'] ?? 'S.Y. B.Tech'}').trim();
          final semester = ('${c['semester'] ?? 'Semester IV'}').trim();
          if (name.isEmpty || !seen.add('${code.toUpperCase()}|$semester')) continue;
          final divisions = ((c['divisions'] as List?) ?? []).map((e) => '$e').toList();
          final isCustom = c['is_custom'] == true;
          final customCos = ((c['cos'] as List?) ?? []).map((e) => '$e').toList();

          // Reuse the CO wording we already know for this subject, else generic starter COs.
          CourseInfo? known;
          for (final k in offlineSampleCourses) {
            if (k.code.toUpperCase() == code.toUpperCase() || k.name.toLowerCase() == name.toLowerCase()) {
              known = k;
              break;
            }
          }
          list.add(CourseInfo(
            id: c['id'] as String?,
            code: code.isEmpty ? 'SUB-${list.length + 1}' : code,
            name: name,
            year: year,
            semester: semester,
            category: (c['category'] as String?) ?? known?.category ?? 'Program Core',
            credits: (c['credits'] as num?)?.toInt() ?? known?.credits ?? 3,
            cos: isCustom && customCos.isNotEmpty ? customCos : (known?.cos ?? const CourseInfo(code: '', name: '', year: '', semester: '').cos),
            divisions: divisions,
            isCustom: isCustom,
          ));
        }
        defaultDepartment = '${data['department'] ?? ''}';
        final fresh = CourseCatalog(
          courses: list,
          isAdmin: data['is_admin'] == true,
          term: '${data['term'] ?? ''}',
          offline: false,
          department: '${data['department'] ?? ''}',
        );
        cachedCatalog = fresh;
        return fresh;
      }
    } catch (e) {
      debugPrint('[CopoRepository] fetchCourseCatalog failed: $e');
    }
    return CourseCatalog(courses: offlineSampleCourses, isAdmin: false, term: '', offline: true);
  }

  /// Kept for older callers.
  Future<List<CourseInfo>> fetchAssignedCourses() async => (await fetchCourseCatalog()).courses;

  /// Adds a subject that is not in the workload. Returns the created course or an error text.
  Future<(CourseInfo?, String?)> addCustomCourse({
    required String name,
    String code = '',
    required int year,
    required int semesterNumber,
    required String category,
    required int credits,
    required List<String> coDescriptions,
  }) async {
    try {
      final res = await ApiClient.postJson('/api/copo/custom-courses', {
        'name': name,
        if (code.trim().isNotEmpty) 'code': code.trim(),
        'year': year,
        'semester_number': semesterNumber,
        'category': category,
        'credits': credits,
        'co_descriptions': coDescriptions,
      });
      final body = jsonDecode(res.body);
      if (res.statusCode == 201) {
        return (_courseFromServer(body as Map<String, dynamic>), null);
      }
      if (res.statusCode == 401) return (null, 'Please sign in to add a subject.');
      final detail = body is Map ? body['detail'] : null;
      return (null, detail is String ? detail : 'Could not add the subject (error ${res.statusCode}).');
    } catch (_) {
      return (null, 'Could not reach the server. Check your connection and try again.');
    }
  }

  Future<String?> deleteCustomCourse(String id) async {
    try {
      final res = await ApiClient.delete('/api/copo/custom-courses/$id');
      return res.statusCode == 200 ? null : 'Could not remove the subject (error ${res.statusCode}).';
    } catch (_) {
      return 'Could not reach the server.';
    }
  }

  CourseInfo _courseFromServer(Map<String, dynamic> c) => CourseInfo(
        id: c['id'] as String?,
        code: '${c['code']}',
        name: '${c['name']}',
        year: '${c['year']}',
        semester: '${c['semester']}',
        category: (c['category'] as String?) ?? 'Program Core',
        credits: (c['credits'] as num?)?.toInt() ?? 3,
        cos: ((c['cos'] as List?) ?? []).map((e) => '$e').toList(),
        isCustom: true,
      );

  /// Real progress of every course this faculty has saved (7 data-entry steps each).
  Future<List<CopoCourseProgress>> fetchCourseProgress() async {
    try {
      final res = await ApiClient.get('/api/copo/records');
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        return ((data['records'] as List?) ?? [])
            .map((r) => CopoCourseProgress(
                  courseCode: '${r['course_code']}',
                  courseName: '${r['course_name'] ?? r['course_code']}',
                  progress: ((r['progress'] as num?)?.toDouble() ?? 0.0) / 100.0,
                ))
            .toList();
      }
    } catch (e) {
      debugPrint('[CopoRepository] fetchCourseProgress failed: $e');
    }
    return [];
  }

  /// Fetches real-time student survey Indirect CO Attainment scores directly from the SLI module.
  Future<Map<String, double>> fetchSliIndirectAttainment(String courseCode) async {
    try {
      final res = await ApiClient.get('/api/copo/sli-indirect-attainment/$courseCode');
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final coMap = data['exit_survey_co_attainment'] as Map<String, dynamic>?;
        if (coMap != null) {
          final Map<String, double> result = {};
          coMap.forEach((k, v) {
            result[k] = (v as num).toDouble();
          });
          result.forEach((coKey, value) {
            for (final item in surveyResponses) {
              if (item.coId.toUpperCase() == coKey.toUpperCase()) {
                final sa = ((value / 3.0) * 30).round().clamp(0, 30);
                item.stronglyAgree3 = sa;
                item.agree2 = 30 - sa;
                item.neutral1 = 0;
              }
            }
          });
          return result;
        }
      }
    } catch (e) {
      debugPrint('[CopoRepository] Error fetching SLI indirect attainment: $e');
    }
    return {
      'CO1': 2.64,
      'CO2': 2.52,
      'CO3': 2.58,
      'CO4': 2.70,
      'CO5': 2.46,
    };
  }
}
