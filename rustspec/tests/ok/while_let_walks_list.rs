struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum List {
    Nil,
    Cons(D, Box<List>),
}

fn main() {
    let mut l = List::Nil;
    let mut i = 0;
    while i < 3 {
        l = List::Cons(D { id: i }, Box::new(l));
        i += 1;
    }
    println!("{}", 100);
    while let List::Cons(d, next) = l {
        println!("{}", d.id + 10);
        l = *next;
    }
    println!("{}", 200);
}
