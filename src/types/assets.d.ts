// Text and asset imports handled by Bun's bundler and runtime.
declare module '*.sql' {
  const content: string;
  export default content;
}

declare module '*.svg' {
  const url: string;
  export default url;
}

declare module '*.png' {
  const url: string;
  export default url;
}

declare module '*.css';
